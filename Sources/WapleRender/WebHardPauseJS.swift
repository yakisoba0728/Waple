enum WebHardPauseJS {
    static let source = #"""
    (function () {
      'use strict';
      if (window.__wapleHardPauseController) { return; }

      var nativeRAF = window.requestAnimationFrame.bind(window);
      var nativeCancelRAF = window.cancelAnimationFrame.bind(window);
      var nativeSetTimeout = window.setTimeout.bind(window);
      // Preserve the bound original; virtual intervals deliberately re-arm native timeouts.
      var nativeSetInterval = window.setInterval.bind(window);
      var nativeClearTimeout = window.clearTimeout.bind(window);
      var nativeClearInterval = window.clearInterval.bind(window);
      var monotonicNow = window.performance.now.bind(window.performance);
      var paused = false;
      var nextVirtualID = 1073741824;
      var records = Object.create(null);

      function report(error) {
        try { window.console.error('[Waple hard pause]', error); } catch (_) {}
      }

      function safely(action) {
        try { action(); } catch (error) { report(error); }
      }

      function allocateID() {
        nextVirtualID += 1;
        if (nextVirtualID >= 2147483647) { nextVirtualID = 1073741824; }
        while (records[nextVirtualID]) { nextVirtualID += 1; }
        return nextVirtualID;
      }

      function normalizedDelay(value) {
        var number = Number(value);
        if (!isFinite(number) || number < 0) { return 0; }
        return number;
      }

      function invokeTimer(record) {
        if (typeof record.handler === 'function') {
          record.handler.apply(window, record.arguments);
        } else {
          (0, eval)(String(record.handler));
        }
      }

      function armRAF(record) {
        if (paused || record.nativeHandle !== null) { return; }
        record.nativeHandle = nativeRAF(function (timestamp) {
          var current = records[record.id];
          if (!current) { return; }
          current.nativeHandle = null;
          delete records[current.id];
          current.callback(timestamp);
        });
      }

      function armTimer(record, delay) {
        if (paused || record.nativeHandle !== null) { return; }
        record.remaining = delay;
        record.deadline = monotonicNow() + delay;
        record.nativeHandle = nativeSetTimeout(function () {
          var current = records[record.id];
          if (!current || paused) { return; }
          current.nativeHandle = null;
          if (current.kind === 'timeout') {
            delete records[current.id];
          } else {
            armTimer(current, current.period);
          }
          invokeTimer(current);
        }, delay);
      }

      function clearTimerRecord(id) {
        var record = records[id];
        if (!record || (record.kind !== 'timeout' && record.kind !== 'interval')) {
          nativeClearTimeout(id);
          nativeClearInterval(id);
          return;
        }
        if (record.nativeHandle !== null) {
          nativeClearTimeout(record.nativeHandle);
          nativeClearInterval(record.nativeHandle);
        }
        delete records[id];
      }

      window.requestAnimationFrame = function (callback) {
        if (typeof callback !== 'function') {
          throw new TypeError('requestAnimationFrame callback must be a function');
        }
        var record = {
          id: allocateID(), kind: 'raf', callback: callback, nativeHandle: null
        };
        records[record.id] = record;
        armRAF(record);
        return record.id;
      };

      window.cancelAnimationFrame = function (id) {
        var record = records[id];
        if (!record || record.kind !== 'raf') {
          nativeCancelRAF(id);
          return;
        }
        if (record.nativeHandle !== null) { nativeCancelRAF(record.nativeHandle); }
        delete records[id];
      };

      window.setTimeout = function (handler, delay) {
        var record = {
          id: allocateID(),
          kind: 'timeout',
          handler: handler,
          arguments: Array.prototype.slice.call(arguments, 2),
          nativeHandle: null,
          deadline: 0,
          remaining: normalizedDelay(delay),
          period: 0
        };
        records[record.id] = record;
        armTimer(record, record.remaining);
        return record.id;
      };

      window.setInterval = function (handler, delay) {
        var period = normalizedDelay(delay);
        var record = {
          id: allocateID(),
          kind: 'interval',
          handler: handler,
          arguments: Array.prototype.slice.call(arguments, 2),
          nativeHandle: null,
          deadline: 0,
          remaining: period,
          period: period
        };
        records[record.id] = record;
        armTimer(record, period);
        return record.id;
      };

      window.clearTimeout = clearTimerRecord;
      window.clearInterval = clearTimerRecord;

      function pauseSchedulers() {
        var now = monotonicNow();
        Object.keys(records).forEach(function (id) {
          var record = records[id];
          if (record.nativeHandle === null) { return; }
          if (record.kind === 'raf') {
            nativeCancelRAF(record.nativeHandle);
          } else {
            record.remaining = Math.max(0, record.deadline - now);
            nativeClearTimeout(record.nativeHandle);
          }
          record.nativeHandle = null;
        });
      }

      function resumeSchedulers() {
        Object.keys(records).forEach(function (id) {
          var record = records[id];
          if (record.nativeHandle !== null) { return; }
          if (record.kind === 'raf') {
            armRAF(record);
          } else {
            armTimer(record, record.remaining);
          }
        });
      }

      var audioEntries = [];
      var audioOutputEntries = typeof WeakMap === 'function' ? new WeakMap() : null;
      var audioPolicyMuted = !!window.__wapleMuted;
      var nativeAudioConnect = window.AudioNode && window.AudioNode.prototype.connect;
      var nativeAudioDisconnect = window.AudioNode && window.AudioNode.prototype.disconnect;
      // A document, and even a running AudioContext, may be completely silent. Report transitions
      // per frame without sampling system audio. Only live Web Audio graphs need a polling timer.
      var outputFrame = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
      var reportedAudio = false;
      var sampleTimer = null;
      var playingMedia = new Set();
      function reportOutput(active) {
        if (active === reportedAudio) { return; }
        reportedAudio = active;
        try {
          window.webkit.messageHandlers.waple.postMessage({type:'audioOutput',frame:outputFrame,active:active});
        } catch (_) {}
      }
      function sampleOutput() {
        if (sampleTimer !== null) { nativeClearTimeout(sampleTimer); sampleTimer = null; }
        if (paused || audioPolicyMuted) { reportOutput(false); return; }
        var active = false, monitor = false;
        playingMedia.forEach(function(media) {
          if (media.paused || media.ended || media.error) { playingMedia.delete(media); return; }
          if (media.muted || media.volume <= 0 || media.readyState < 2) { return; }
          var tracks = media.audioTracks;
          if (tracks) {
            for (var i=0; i<tracks.length; ++i) { if (tracks[i].enabled) { active=true; break; } }
          } else if (media.tagName === 'AUDIO' || media.webkitAudioDecodedByteCount > 0) { active=true; }
        });
        audioEntries.forEach(function(entry) {
          if (!entry.meter || entry.context.state !== 'running') { return; }
          monitor = true;
          if (active) { return; }
          entry.meter.getFloatTimeDomainData(entry.samples);
          for (var i=0; i<entry.samples.length; ++i) {
            if (Math.abs(entry.samples[i]) > 0.00001) { active=true; break; }
          }
        });
        reportOutput(active);
        if (monitor) { sampleTimer = nativeSetTimeout(sampleOutput, 200); }
      }
      function trackMediaOutput(event) {
        var media = event.target;
        if (!(media instanceof HTMLMediaElement)) { return; }
        if (event.type === 'playing') {
          playingMedia.add(media);
          if (paused) { rememberMediaElement(media); }
        }
        if (audioPolicyMuted && !media.muted) { applyElementMute(media); }
        if (event.type === 'emptied' || event.type === 'waiting' || event.type === 'pause' ||
            event.type === 'ended' || event.type === 'error') { playingMedia.delete(media); }
        sampleOutput();
      }
      var outputEvents = ['playing','pause','ended','volumechange','waiting','emptied','error'];
      outputEvents.forEach(function(name) { document.addEventListener(name, trackMediaOutput, true); });
      // new Audio() may never be attached to the DOM. Listen on those elements as well.
      if (window.HTMLMediaElement) {
        var nativePlay = window.HTMLMediaElement.prototype.play;
        window.HTMLMediaElement.prototype.play = function() {
          var media = this;
          // A connected element can be detached after play(). Re-registering the same
          // listener is idempotent and does not retain elements once the page lets go.
          outputEvents.forEach(function(name) { media.addEventListener(name, trackMediaOutput); });
          media.addEventListener('play', captureMediaStartedWhilePaused);
          applyElementMute(media);
          return nativePlay.apply(media, arguments);
        };
      }
      window.addEventListener('pagehide', function() {
        if (sampleTimer !== null) { nativeClearTimeout(sampleTimer); sampleTimer = null; }
        reportOutput(false);
      });
      window.addEventListener('pageshow', sampleOutput);

      function redirectedDestination(node, destination) {
        var entry = audioOutputEntries && audioOutputEntries.get(node.context);
        return entry && entry.policyGain && node !== entry.policyGain && destination === node.context.destination
          ? entry.policyGain : destination;
      }
      if (nativeAudioConnect && nativeAudioDisconnect) {
        window.AudioNode.prototype.connect = function(destination) {
          var args = Array.prototype.slice.call(arguments);
          args[0] = redirectedDestination(this, destination);
          var result = nativeAudioConnect.apply(this, args);
          return args[0] !== destination ? destination : result;
        };
        window.AudioNode.prototype.disconnect = function() {
          var args = Array.prototype.slice.call(arguments);
          if (args.length && typeof args[0] === 'object') { args[0] = redirectedDestination(this, args[0]); }
          return nativeAudioDisconnect.apply(this, args);
        };
      }
      function applyElementMute(element) {
        if (audioPolicyMuted) {
          if (element.__wapleWasMuted === undefined) { element.__wapleWasMuted = element.muted; }
          if (!element.muted) { element.muted = true; }
        } else if (element.__wapleWasMuted !== undefined) {
          element.muted = element.__wapleWasMuted;
          element.__wapleWasMuted = undefined;
        }
      }
      function applyMediaMute() {
        allMediaElements().forEach(applyElementMute);
      }

      function setAudioMuted(muted) {
        audioPolicyMuted = !!muted;
        window.__wapleMuted = audioPolicyMuted;
        audioEntries.forEach(function(entry) {
          if (entry.policyGain) { entry.policyGain.gain.value = audioPolicyMuted ? 0 : 1; }
        });
        applyMediaMute();
        sampleOutput();
      }
      Object.defineProperty(window, '__wapleSetAudioMuted', {
        value: function(muted) {
          setAudioMuted(muted);
          postStateToChildren();
        }
      });

      if (window.MutationObserver) {
        new window.MutationObserver(function () {
          if (audioPolicyMuted) { applyMediaMute(); }
        }).observe(document, { childList: true, subtree: true });
      }
      document.addEventListener('volumechange', function (event) {
        if (audioPolicyMuted && event.target instanceof HTMLMediaElement && !event.target.muted) {
          applyMediaMute();
        }
      }, true);
      if (audioPolicyMuted) { applyMediaMute(); }


      function removeAudioEntry(entry) {
        var index = audioEntries.indexOf(entry);
        if (index >= 0) { audioEntries.splice(index, 1); }
        if (audioOutputEntries) { audioOutputEntries.delete(entry.context); }
      }

      function enqueueAudio(entry, transition, onCompletion) {
        entry.chain = entry.chain.catch(function (error) {
          report(error);
        }).then(function () {
          if (entry.context.state === 'closed') {
            removeAudioEntry(entry);
            return;
          }
          return Promise.resolve().then(transition).then(function () {
            if (entry.context.state === 'closed') {
              removeAudioEntry(entry);
              return;
            }
            if (onCompletion) { onCompletion(); }
          });
        }).catch(function (error) {
          report(error);
        });
        return entry.chain;
      }

      function requestAudioState(entry, desiredState, ownedResume) {
        entry.controllerDesiredState = desiredState;
        var generation = ++entry.controllerGeneration;
        return enqueueAudio(entry, function () {
          if (generation !== entry.controllerGeneration) { return; }
          if (entry.context.state === desiredState) { return; }
          return desiredState === 'running'
            ? entry.nativeResume()
            : entry.nativeSuspend();
        }, function () {
          if (generation === entry.controllerGeneration &&
              ownedResume && !paused && entry.context.state === 'running') {
            entry.resumeAfterPause = false;
          }
        });
      }

      function trackAudioContext(context) {
        var entry = {
          context: context,
          nativeResume: context.resume.bind(context),
          nativeSuspend: context.suspend.bind(context),
          pageDesiredState: context.state,
          controllerDesiredState: context.state,
          controllerGeneration: 0,
          chain: Promise.resolve(),
          resumeAfterPause: false
        };
        audioEntries.push(entry);
        // A unity output gain changes loudness without suspending the AudioContext's clock.
        if (audioOutputEntries && nativeAudioConnect && typeof context.createGain === 'function') {
          try {
            entry.policyGain = context.createGain();
            entry.policyGain.gain.value = audioPolicyMuted ? 0 : 1;
            nativeAudioConnect.call(entry.policyGain, context.destination);
            audioOutputEntries.set(context, entry);
            if (typeof context.createAnalyser === 'function') {
              entry.meter = context.createAnalyser();
              entry.meter.fftSize = 512;
              entry.samples = new Float32Array(entry.meter.fftSize);
              // A side branch leaves the destination signal and channel layout unchanged.
              nativeAudioConnect.call(entry.policyGain, entry.meter);
              context.addEventListener('statechange', function() {
                if (context.state === 'closed') { removeAudioEntry(entry); }
                sampleOutput();
              });
              sampleOutput();
            }
          } catch (error) { report(error); }
        }

        try {
          Object.defineProperty(context, 'resume', {
            configurable: true,
            value: function () {
              entry.pageDesiredState = 'running';
              // F574: pause 중 페이지가 직접 resume() 을 호출하면 running 의사가 명확하므로
              // 해제 시 재개 대상으로 표시 — 표시하지 않으면(자동재생 정책 등으로 suspended
              // 상태에서 pause 진입한 컨텍스트) 해제 후에도 영구 suspended 로 남는다.
              if (paused) { entry.resumeAfterPause = true; }
              return enqueueAudio(entry, function () {
                return Promise.resolve(entry.nativeResume()).then(function () {
                  if (paused) { return entry.nativeSuspend(); }
                });
              });
            }
          });
          Object.defineProperty(context, 'suspend', {
            configurable: true,
            value: function () {
              entry.pageDesiredState = 'suspended';
              entry.resumeAfterPause = false;
              return enqueueAudio(entry, entry.nativeSuspend);
            }
          });
        } catch (error) {
          report(error);
        }

        if (paused) {
          // pause 중 생성된 running 컨텍스트는 pauseAudioContexts 를 거치지 않으므로
          // 여기서 재개 대상으로 표시하지 않으면 해제 후에도 영구 suspended 로 남는다.
          // (pageDesiredState 는 위에서 context.state 로 초기화되어 같은 값)
          if (context.state === 'running') { entry.resumeAfterPause = true; }
          requestAudioState(entry, 'suspended', false);
        }
        return context;
      }

      var audioConstructorWrappers = [];

      function wrapperForAudioConstructor(Original, name) {
        for (var index = 0; index < audioConstructorWrappers.length; index += 1) {
          if (audioConstructorWrappers[index].original === Original) {
            return audioConstructorWrappers[index].wrapper;
          }
        }
        function WrappedAudioContext() {
          if (!new.target) { throw new TypeError(name + ' requires new'); }
          var args = Array.prototype.slice.call(arguments);
          var target = new.target === WrappedAudioContext ? Original : new.target;
          return trackAudioContext(Reflect.construct(Original, args, target));
        }
        Object.setPrototypeOf(WrappedAudioContext, Original);
        WrappedAudioContext.prototype = Original.prototype;
        audioConstructorWrappers.push({ original: Original, wrapper: WrappedAudioContext });
        return WrappedAudioContext;
      }

      function wrapAudioConstructor(name) {
        var Original = window[name];
        if (typeof Original !== 'function') { return; }
        var WrappedAudioContext = wrapperForAudioConstructor(Original, name);
        try {
          Object.defineProperty(window, name, {
            value: WrappedAudioContext, writable: true, configurable: true
          });
        } catch (error) {
          window[name] = WrappedAudioContext;
        }
      }

      function pauseAudioContexts() {
        audioEntries.slice().forEach(function (entry) {
          if (entry.context.state === 'closed') {
            removeAudioEntry(entry);
            return;
          }
          if (entry.context.state === 'running') {
            if (entry.pageDesiredState === 'running') {
              entry.resumeAfterPause = true;
            }
            requestAudioState(entry, 'suspended', false);
          } else if (entry.controllerDesiredState === 'running') {
            requestAudioState(entry, 'suspended', false);
          }
        });
      }

      function resumeAudioContexts() {
        audioEntries.slice().forEach(function (entry) {
          if (entry.context.state === 'closed') {
            removeAudioEntry(entry);
          } else if (entry.resumeAfterPause && entry.pageDesiredState === 'running') {
            requestAudioState(entry, 'running', true);
          }
        });
      }

      safely(function () { wrapAudioConstructor('AudioContext'); });
      safely(function () { wrapAudioConstructor('webkitAudioContext'); });

      var pauseClass = '__waple-hard-paused';
      var animationStyleID = '__waple-hard-pause-style';
      var knownAnimations = [];
      var animationsToResume = [];
      var animationObserver = null;
      var nativeElementAnimate = null;
      var nativeAnimationPlay = null;
      var resumingOwnedAnimation = false;

      function allAnimations() {
        if (typeof document.getAnimations !== 'function') { return []; }
        return document.getAnimations();
      }

      function rememberAnimation(animation) {
        if (animationsToResume.indexOf(animation) < 0) {
          animationsToResume.push(animation);
        }
        try { animation.pause(); } catch (error) { report(error); }
      }

      function rememberAnimationStartedWhilePaused(animation) {
        if (!paused || !animation) { return; }
        if (knownAnimations.indexOf(animation) < 0) {
          knownAnimations.push(animation);
        }
        rememberAnimation(animation);
      }

      function installAnimationAPIObservation() {
        if (window.Element && window.Element.prototype) {
          var animateDescriptor = Object.getOwnPropertyDescriptor(
            window.Element.prototype, 'animate');
          if (animateDescriptor && typeof animateDescriptor.value === 'function') {
            nativeElementAnimate = animateDescriptor.value;
            animateDescriptor.value = function () {
              var animation = nativeElementAnimate.apply(this, arguments);
              rememberAnimationStartedWhilePaused(animation);
              return animation;
            };
            Object.defineProperty(window.Element.prototype, 'animate', animateDescriptor);
          }
        }
        if (window.Animation && window.Animation.prototype) {
          var playDescriptor = Object.getOwnPropertyDescriptor(
            window.Animation.prototype, 'play');
          if (playDescriptor && typeof playDescriptor.value === 'function') {
            nativeAnimationPlay = playDescriptor.value;
            playDescriptor.value = function () {
              var result = nativeAnimationPlay.apply(this, arguments);
              if (!resumingOwnedAnimation) {
                rememberAnimationStartedWhilePaused(this);
              }
              return result;
            };
            Object.defineProperty(window.Animation.prototype, 'play', playDescriptor);
          }
        }
      }

      function ensureAnimationStyle() {
        if (document.getElementById(animationStyleID)) { return; }
        var parent = document.head || document.documentElement;
        if (!parent) { return; }
        var style = document.createElement('style');
        style.id = animationStyleID;
        style.textContent =
          'html.' + pauseClass + ', html.' + pauseClass + ' *, ' +
          'html.' + pauseClass + '::before, html.' + pauseClass + '::after, ' +
          'html.' + pauseClass + ' *::before, html.' + pauseClass + ' *::after {' +
          'animation-play-state: paused !important;}';
        parent.appendChild(style);
      }

      function pauseAnimations() {
        ensureAnimationStyle();
        knownAnimations = allAnimations();
        knownAnimations.forEach(function (animation) {
          if (animation.playState === 'running' || animation.playState === 'pending') {
            rememberAnimation(animation);
          }
        });
        if (document.documentElement) {
          document.documentElement.classList.add(pauseClass);
        }
      }

      function captureAnimationsCreatedWhilePaused() {
        if (!paused) { return; }
        allAnimations().forEach(function (animation) {
          if (knownAnimations.indexOf(animation) >= 0) { return; }
          knownAnimations.push(animation);
          if (animation.playState !== 'idle' && animation.playState !== 'finished') {
            rememberAnimation(animation);
          }
        });
      }

      function queueAnimationCapture() {
        Promise.resolve().then(captureAnimationsCreatedWhilePaused);
      }

      function installAnimationObservation() {
        if (animationObserver || !document.documentElement || !window.MutationObserver) { return; }
        animationObserver = new MutationObserver(queueAnimationCapture);
        animationObserver.observe(document.documentElement, {
          childList: true, subtree: true, attributes: true
        });
      }

      function resumeAnimations() {
        if (document.documentElement) {
          document.documentElement.classList.remove(pauseClass);
        }
        var recorded = animationsToResume.slice();
        animationsToResume = [];
        knownAnimations = [];
        recorded.forEach(function (animation) {
          if (animation.playState !== 'idle' && animation.playState !== 'finished') {
            try {
              resumingOwnedAnimation = true;
              animation.play();
            } catch (error) {
              report(error);
            } finally {
              resumingOwnedAnimation = false;
            }
          }
        });
      }

      // HTMLMediaElement(<video>/<audio>)는 rAF/타이머/WAAPI/AudioContext 와 별개의 자체
      // 재생 루프 — pauseAnimations 와 같은 구조(정지 시 재생중이던 것만 기록 후 pause,
      // 재개 시 그것만 play)로 정지한다.
      var mediaToResume = [];

      function rememberMediaElement(media) {
        if (mediaToResume.indexOf(media) < 0) { mediaToResume.push(media); }
        try { media.pause(); } catch (error) { report(error); }
      }

      function allMediaElements() {
        var elements = new Set(playingMedia);
        if (mediaToResume) { mediaToResume.forEach(function(el){ elements.add(el); }); }
        if (document.querySelectorAll) {
          Array.prototype.forEach.call(document.querySelectorAll('video, audio'), function(el){ elements.add(el); });
        }
        return Array.from(elements);
      }

      function pauseMediaElements() {
        allMediaElements().forEach(function (media) {
          // 자연 종료된 미디어는 paused=false 로 남을 수 있다 — 재개 시 처음부터
          // 재재생하면 페이지 의도를 왜곡하므로 기록하지 않는다.
          if (!media.paused && !media.ended) {
            rememberMediaElement(media);
          }
        });
      }

      // pause 중 시작된 재생(동적 <video autoplay> 추가, 스크립트 play()) 캡처.
      // 'play' 이벤트는 버블하지 않지만 capture 리스너로 문서 레벨에서 잡힌다
      // (animationstart 캡처 리스너와 동일 구조). 재개 시 우리가 부르는 play() 도
      // 이 리스너를 지나지만 그 시점엔 paused === false 라 no-op.
      function captureMediaStartedWhilePaused(event) {
        if (!paused) { return; }
        var media = event.target;
        if (media && typeof media.pause === 'function') {
          rememberMediaElement(media);
        }
      }

      function resumeMediaElements() {
        var recorded = mediaToResume.slice();
        mediaToResume = [];
        recorded.forEach(function (media) {
          if (media.ended) { return; }
          try {
            var result = media.play();
            // play() 는 자동재생 정책 등으로 거부될 수 있는 Promise 반환 — 로깅만.
            if (result && typeof result.catch === 'function') {
              result.catch(report);
            }
          } catch (error) {
            report(error);
          }
        });
      }

      safely(installAnimationAPIObservation);
      document.addEventListener('animationstart', queueAnimationCapture, true);
      document.addEventListener('transitionrun', queueAnimationCapture, true);
      document.addEventListener('transitionstart', queueAnimationCapture, true);
      document.addEventListener('play', captureMediaStartedWhilePaused, true);
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function () {
          installAnimationObservation();
          if (paused) { pauseAnimations(); pauseMediaElements(); }
        });
      } else {
        installAnimationObservation();
      }

      var controller = {
        version: 1,
        isPaused: function () { return paused; },
        setPaused: function (next) {
          next = !!next;
          if (next === paused) { return; }
          paused = next;
          if (paused) {
            safely(pauseSchedulers);
            safely(pauseAudioContexts);
            safely(pauseAnimations);
            safely(pauseMediaElements);
            safely(postStateToChildren);
          } else {
            safely(resumeMediaElements);
            safely(resumeAnimations);
            safely(resumeAudioContexts);
            safely(resumeSchedulers);
            safely(postStateToChildren);
          }
          safely(sampleOutput);
        }
      };

      try {
        Object.defineProperty(window, '__wapleHardPauseController', {
          value: controller, writable: false, configurable: false
        });
      } catch (error) {
        window.__wapleHardPauseController = controller;
      }

      var frameChannel = 'waple-hard-pause';
      var frameVersion = 1;

      function frameMessage(type) {
        return {
          channel: frameChannel,
          version: frameVersion,
          type: type,
          paused: paused,
          muted: audioPolicyMuted
        };
      }

      function isDirectChild(source) {
        for (var index = 0; index < window.frames.length; index += 1) {
          try {
            if (window.frames[index] === source) { return true; }
          } catch (_) {}
        }
        return false;
      }

      function postStateToChildren() {
        for (var index = 0; index < window.frames.length; index += 1) {
          try {
            window.frames[index].postMessage(frameMessage('state'), '*');
          } catch (error) {
            report(error);
          }
        }
      }

      window.addEventListener('message', function (event) {
        var message = event.data;
        if (!message ||
            message.channel !== frameChannel ||
            message.version !== frameVersion) {
          return;
        }
        if (message.type === 'requestState' && isDirectChild(event.source)) {
          try {
            event.source.postMessage(frameMessage('state'), '*');
          } catch (error) {
            report(error);
          }
          return;
        }
        if (message.type === 'state' &&
            window.parent !== window &&
            event.source === window.parent) {
          var muteChanged = typeof message.muted === 'boolean' && message.muted !== audioPolicyMuted;
          if (muteChanged) { setAudioMuted(message.muted); }
          var pauseChanged = paused !== !!message.paused;
          controller.setPaused(!!message.paused);
          if (muteChanged && !pauseChanged) { postStateToChildren(); }
        }
      }, false);

      if (window.parent !== window) {
        try {
          window.parent.postMessage({
            channel: frameChannel,
            version: frameVersion,
            type: 'requestState'
          }, '*');
        } catch (error) {
          report(error);
        }
      }

      window.addEventListener('load', postStateToChildren, true);
    })();
    """#
}
