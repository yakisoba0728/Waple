/// WebKit's native ServiceWorkerContainer does not register scripts for custom schemes.
/// A wallpaper gets a dedicated in-memory Worker per local scope, tied to this document.
/// Only explicit same-project GET fetches can be intercepted. No persistent registrations,
/// other windows, navigation, native resource requests, push or background synchronization.
enum WallpaperWorkerJS {
    static let source = #"""
    (function installWallpaperWorkers() {
      if (!isAllowedWindow(window) || typeof Worker !== 'function' ||
          typeof MessageChannel !== 'function' || typeof window.fetch !== 'function') { return; }
      var rawFetch = window.fetch.bind(window);
      var workers = new Map(), installing = new Map();
      var container = new EventTarget(), controller = null, signalReady;
      var ready = new Promise(function(resolve) { signalReady = resolve; });
      var pageURL = window.location.href;
      var maxBytes = 8 * 1024 * 1024;
      function localURL(input, base) {
        var url = new URL(input, base);
        if (url.protocol !== ASSET_PROTOCOL || url.host !== ASSET_HOST || url.username || url.password) {
          throw new DOMException('Expected a wallpaper-local URL', 'SecurityError');
        }
        url.hash = '';
        return url;
      }
      function matching(url) {
        var found;
        workers.forEach(function(value, scope) {
          if (url.startsWith(scope) && (!found || scope.length > found.scope.length)) { found = value; }
        });
        return found;
      }
      function selectController() {
        var reg = matching(pageURL);
        var active = reg ? reg.active : null;
        if (controller === active) { return; }
        controller = active;
        var event = new Event('controllerchange');
        container.dispatchEvent(event);
        if (typeof container.oncontrollerchange === 'function') { container.oncontrollerchange(event); }
        if (reg) { signalReady(reg); }
      }
      // A control port keeps bootstrap and intercepted fetches out of user message handlers.
      // The worker has its own global and cannot reach the page or its native message bridge.
      function bootstrap(scriptURL, scope, pageURL, limit) {
        var port, next = 0, loads = new Map();
        var client = {
          id:'wallpaper', url:pageURL, type:'window',
          postMessage:function(data, transfer) { self.postMessage(data, transfer || []); }
        };
        self.skipWaiting = function(){ return Promise.resolve(); };
        self.clients = {
          claim:function(){ return Promise.resolve(); },
          get:function(id){ return Promise.resolve(id === client.id ? client : undefined); },
          matchAll:function(){ return Promise.resolve([client]); }
        };
        self.registration = {scope:scope, active:{scriptURL:scriptURL, state:'activated'}};
        function send(message, transfer) { port.postMessage(message, transfer || []); }
        async function dispatch(type, request) {
          var event = new Event(type), pending = [], response;
          event.waitUntil = function(value) { pending.push(Promise.resolve(value)); };
          if (request) {
            event.request = request; event.clientId = client.id;
            event.respondWith = function(value) {
              if (response) { throw new DOMException('Already answered', 'InvalidStateError'); }
              response = Promise.resolve(value);
            };
          }
          self.dispatchEvent(event);
          if (typeof self['on' + type] === 'function') { self['on' + type](event); }
          await Promise.all(pending);
          return response;
        }
        // The cache belongs to this worker only. Keep response bytes under one shared
        // budget, including pending addAll batches, and never touch a persistent web store.
        var stores = new Map(), used = 0, entryCount = 0;
        function cacheKey(input) {
          var url = new URL(input && input.url || input, scriptURL);
          if (input && input.method && input.method !== 'GET') { throw new TypeError('GET only'); }
          url.hash = '';
          return url.href;
        }
        function match(entry) {
          if (!entry) { return undefined; }
          return new Response([204,205,304].includes(entry.status) ? null : entry.bytes.slice(0),
                              {status:entry.status, headers:entry.headers});
        }
        function makeCache() {
          var entries = new Map();
          async function put(input, response) {
            var key=cacheKey(input);
            if (!(response instanceof Response) || response.status === 206) { throw new TypeError('Invalid response'); }
            var bytes=await response.arrayBuffer();
            var old=entries.get(key), total=used + bytes.byteLength - (old ? old.bytes.byteLength : 0);
            if (total > limit || (!old && entryCount >= 128)) {
              throw new DOMException('Worker cache is full', 'QuotaExceededError');
            }
            entries.set(key,{bytes:bytes,status:response.status,headers:Array.from(response.headers)});
            used=total;
            if (!old) { ++entryCount; }
          }
          async function add(input) { return put(input,await self.fetch(input)); }
          function remove(input) {
            var key=cacheKey(input), old=entries.get(key);
            if (!old) { return false; }
            used-=old.bytes.byteLength; --entryCount;
            return entries.delete(key);
          }
          return {
            put:put, add:add,
            addAll:async function(inputs){for (var input of inputs) {await add(input);}},
            match:async function(input){return match(entries.get(cacheKey(input)));},
            matchAll:async function(input){
              if (input === undefined) { return Array.from(entries.values(),match); }
              var one=match(entries.get(cacheKey(input))); return one ? [one] : [];
            },
            keys:async function(){return Array.from(entries.keys(),function(url){return new Request(url);});},
            delete:async function(input){return remove(input);},
            clear:function(){entries.forEach(function(_, key){remove(key);});}
          };
        }
        Object.defineProperty(self, 'caches', {value:{
          open:async function(name){
            if (!stores.has(name)) {
              if (stores.size>=16) {throw new DOMException('Too many caches','QuotaExceededError');}
              stores.set(name,makeCache());
            }
            return stores.get(name);
          },
          keys:async function(){return Array.from(stores.keys());},
          has:async function(name){return stores.has(name);},
          delete:async function(name){
            if (!stores.has(name)) {return false;}
            stores.get(name).clear(); return stores.delete(name);
          },
          match:async function(input,options){
            for (var pair of stores) {
              if (options && options.cacheName && pair[0]!==options.cacheName) {continue;}
              var hit=await pair[1].match(input); if (hit) {return hit;}
            }
          }
        }});
        var connected;
        var connectedPromise = new Promise(function(resolve) { connected=resolve; });
        self.fetch = async function(input, options) {
          var url = new URL(input && input.url || input, scriptURL);
          var method = options && options.method || input && input.method || 'GET';
          if (method !== 'GET' || loads.size >= 32) { throw new TypeError('Local GET required'); }
          await connectedPromise;
          return new Promise(function(resolve, reject) {
            var id = ++next;
            loads.set(id, {resolve:resolve, reject:reject});
            send({op:'read', id:id, url:url.href});
          });
        };
        async function receive(event) {
          var msg = event.data;
          if (msg.op === 'data') {
            var job = loads.get(msg.id);
            if (!job) { return; }
            loads.delete(msg.id);
            if (msg.error) { job.reject(new TypeError(msg.error)); }
            else { job.resolve(new Response(msg.body, {status:msg.status, headers:msg.headers})); }
          } else if (msg.op === 'fetch') {
            try {
              var request = new Request(msg.url, {method:'GET',headers:msg.headers});
              var result = await dispatch('fetch', request);
              if (!result) { send({op:'pass', id:msg.id}); return; }
              if (!(result instanceof Response)) { throw new TypeError('Expected a response'); }
              var body = await result.arrayBuffer();
              if (body.byteLength > limit) { throw new RangeError('Response too large'); }
              send({op:'response', id:msg.id, body:body, status:result.status,
                    headers:Array.from(result.headers)}, [body]);
            } catch(e) { send({op:'error', id:msg.id, error:String(e)}); }
          }
        }
        self.addEventListener('message', function(event) {
          if (port) {
            Object.defineProperty(event, 'source', {value:client});
            event.waitUntil = function(value) { Promise.resolve(value).catch(function(){}); };
            return;
          }
          event.stopImmediatePropagation();
          port = event.ports[0]; port.onmessage = receive; connected();
          dispatch('install').then(function(){return dispatch('activate');})
            .then(function(){send({op:'activated'});},function(e){send({op:'failed',error:String(e)});});
        }, true);
      }
      var bootstrapText = '(' + bootstrap.toString() + ')';
      async function read(input, limit) {
        var url = localURL(input, pageURL);
        var response = await rawFetch(url.href);
        if (!response.ok) { throw new TypeError('Could not read wallpaper asset'); }
        if (Number(response.headers.get('Content-Length')) > limit) { throw new RangeError('Asset too large'); }
        var bytes = await response.arrayBuffer();
        if (bytes.byteLength > limit) { throw new RangeError('Asset too large'); }
        return {body:bytes, headers:Array.from(response.headers), status:response.status};
      }
      async function install(script, scope) {
        var source = await read(script.href, 2 * 1024 * 1024);
        var preamble = bootstrapText + '(' + [script.href, scope, pageURL, maxBytes].map(function(x){
          return JSON.stringify(x);
        }).join(',') + ');\n';
        var blob = URL.createObjectURL(new Blob([preamble,source.body], {type:'text/javascript'}));
        var worker;
        try { worker = new Worker(blob); } finally { URL.revokeObjectURL(blob); }
        var channel = new MessageChannel(), port = channel.port1, pending = new Map(), next = 0;
        var active = new EventTarget(), reg = new EventTarget();
        var accept, reject;
        var activation = new Promise(function(a,b){accept=a;reject=b;});
        var timeout = setTimeout(function(){reject(new TypeError('Worker timed out'));},10000);
        active.state='installing'; active.scriptURL=script.href;
        active.postMessage=function(data, transfer){worker.postMessage(data, transfer || []);};
        reg.scope=scope; reg.installing=active; reg.waiting=null; reg.active=null;
        function retire() {
          worker.terminate(); port.close();
          active.state='redundant'; reg.active=null;
          pending.forEach(function(job){job.pass();}); pending.clear();
          active.dispatchEvent(new Event('statechange'));
        }
        reg.unregister=async function(){
          if (workers.get(scope) !== reg) { return false; }
          workers.delete(scope); retire(); selectController(); return true;
        };
        reg.update=function(){return register(script.href,{scope:scope},true);};
        reg.intercept=function(url, headers, fallback) {
          if (pending.size >= 32) { return fallback(); }
          return new Promise(function(resolve, reject) {
            var id = ++next, timer = setTimeout(pass, 5000);
            function pass() { clearTimeout(timer); pending.delete(id); resolve(fallback()); }
            pending.set(id, {resolve:resolve, reject:reject, timer:timer, pass:pass});
            port.postMessage({op:'fetch', id:id, url:url, headers:headers});
          });
        };
        worker.onmessage=function(event) {
          var message = new MessageEvent('message',{data:event.data, ports:event.ports});
          Object.defineProperty(message, 'source', {value:active});
          container.dispatchEvent(message);
          if (typeof container.onmessage === 'function') { container.onmessage(message); }
        };
        worker.onerror=function(){reject(new TypeError('Worker script error'));};
        port.onmessage=async function(event) {
          var msg=event.data;
          if (msg.op==='activated') { accept(); return; }
          if (msg.op==='failed') { reject(new TypeError(msg.error)); return; }
          if (msg.op==='read') {
            try {
              var result=await read(msg.url, maxBytes);
              result.op='data'; result.id=msg.id;
              port.postMessage(result, [result.body]);
            } catch(e) { port.postMessage({op:'data',id:msg.id,error:String(e)}); }
            return;
          }
          var job=pending.get(msg.id);
          if (!job) { return; }
          pending.delete(msg.id); clearTimeout(job.timer);
          if (msg.op==='pass') { job.pass(); }
          else if (msg.op==='response') {
            try {
              var empty = [204,205,304].includes(msg.status);
              job.resolve(new Response(empty ? null : msg.body, {status:msg.status, headers:msg.headers}));
            } catch(e) { job.reject(e); }
          } else { job.reject(new TypeError(msg.error)); }
        };
        worker.postMessage(null,[channel.port2]);
        try { await activation; } catch(e) { retire(); throw e; } finally { clearTimeout(timeout); }
        var old=workers.get(scope);
        if (old) { await old.unregister(); }
        active.state='activated'; reg.active=active; reg.installing=null;
        workers.set(scope,reg); selectController();
        return reg;
      }
      async function register(input, options, force) {
        var script=localURL(input, pageURL), root=new URL('.',script).href;
        if (script.pathname.startsWith('/.waple-resource/') || !/\.m?js$/i.test(script.pathname)) {
          throw new DOMException('Expected a local worker script','SecurityError');
        }
        var scope=options && options.scope ? localURL(options.scope,pageURL).href : root;
        if (!scope.startsWith(root)) { throw new DOMException('Scope exceeds directory','SecurityError'); }
        if (installing.has(scope)) { return installing.get(scope); }
        var old=workers.get(scope);
        if (!force && old && old.active.scriptURL === script.href) { return old; }
        if (!old && workers.size + installing.size >= 8) { throw new RangeError('Too many workers'); }
        var job=install(script,scope);
        installing.set(scope,job);
        try { return await job; } finally { installing.delete(scope); }
      }
      Object.defineProperties(container,{
        controller:{get:function(){return controller;}},
        ready:{get:function(){return ready;}}
      });
      container.register=function(url,options){return register(url,options,false);};
      container.getRegistration=async function(url){return matching(localURL(url || pageURL,pageURL).href);};
      container.getRegistrations=async function(){return Array.from(workers.values());};
      container.startMessages=function(){};
      try { Object.defineProperty(navigator,'serviceWorker',{value:container, configurable:true}); }
      catch(e) { return; }
      window.fetch=function(input,options) {
        function fallback(){return rawFetch(input,options);}
        var method=(options && options.method) || (input && input.method) || 'GET';
        if (!controller || method !== 'GET' || (options && options.signal)) { return fallback(); }
        var url;
        try { url=localURL(input && input.url || input,pageURL); } catch(e) { return fallback(); }
        var reg=matching(url.href);
        if (!reg || reg.active!==controller || url.pathname.startsWith('/.waple-resource/')) { return fallback(); }
        var headers=new Headers((options && options.headers) || (input && input.headers));
        return reg.intercept(url.href,Array.from(headers),fallback);
      };
      window.addEventListener('pagehide',function(){ workers.forEach(function(reg){reg.unregister();}); });
    })();
    """#
}
