import Foundation

public enum VideoFallbackHTML {
    /// F576: volume 은 배경별 VideoSettings 값(정상 경로 VideoRenderer 와 동일 의미론).
    /// 0(기본)이면 muted 고정으로 autoplay 를 보장하고, 양수면 muted 없이 해당 음량으로 재생한다.
    ///
    /// **[r3-M14] rate 도 같은 규약이다.** 종전 이 폴백은 배속을 **한 번도** 적용하지 않았다 —
    /// ffmpeg 미설치 + webm 조합에서 배경이 이 경로로 뜨면 사용자가 고른 배속이 마운트 시점에도
    /// 라이브 변경에도 반영되지 않고 항상 1× 로 재생됐다(음량과는 별개 축이라 F576 이 음량만
    /// 심으면서 함께 닫히지 않았다). 기본값 1 = 등속이라 무회귀다.
    public static func html(forVideoFile name: String, volume: Float = 0, rate: Float = 1,
                            fitMode: FitMode = .fill) -> String {
        // URL이 HTML 속성에 들어가므로 '&' 엔티티와 query/fragment 구분자도 경로 바이트로 보존한다.
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "&?#"))
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        let clamped = max(0, min(1, volume))
        let mutedAttr = clamped > 0 ? "" : " muted"
        // <video> 에 volume 속성은 없으므로 스크립트로 프로퍼티 설정.
        let volumeScript = clamped > 0
            ? "<script>document.querySelector('video').volume=\(String(format: "%.3f", clamped));</script>"
            : ""
        // 배속도 속성이 아니라 프로퍼티다. `defaultPlaybackRate` 를 **함께** 세운다 — 아래
        // watchdog 의 `onerror` 가 `src` 를 재설정하면 `playbackRate` 는 `defaultPlaybackRate`
        // 로 리셋되므로, 그것만 세우면 디코드 오류 한 번에 배속이 조용히 1× 로 돌아간다.
        let clampedRate = max(VideoSettings.minRate, min(VideoSettings.maxRate, rate))
        let rateScript = clampedRate == 1
            ? ""
            : "<script>(function(){var v=document.querySelector('video');if(!v){return;}"
                + "v.defaultPlaybackRate=\(String(format: "%.3f", clampedRate));"
                + "v.playbackRate=\(String(format: "%.3f", clampedRate));})();</script>"
        // 감사 V06: 정상 경로(VideoRenderer.videoGravity)와 같은 fitMode 를 object-fit 에 매핑.
        let objectFit: String
        switch fitMode {
        case .fit: objectFit = "contain"      // .resizeAspect
        case .fill: objectFit = "cover"       // .resizeAspectFill
        case .stretch: objectFit = "fill"     // .resize
        }
        // WE 의 동영상 래퍼(webwallpaper64.exe 주입 원문 @파일오프셋 0x1198f0)에 있는 두 훅을
        // 같이 심는다. 원문은 이렇게 끝난다:
        //   v.onerror = function() {var oldSrc = v.src.toString();v.src = '';v.src = oldSrc;};
        //   v.onended = function() {v.play();window.wallpaperOnVideoEnded();};
        //
        //  · onerror 재설정 — 디코드/스트림 오류로 <video> 가 죽으면 벽지가 **검은 화면으로
        //    영구 고정**된다. src 를 비웠다 되돌리면 미디어 로더가 처음부터 다시 붙는다.
        //    스킴 핸들러가 Range 로 조각을 주는 구조라(206) 이 부류가 실제로 난다.
        //  · onended — HTML의 loop 속성은 정상 종료 이벤트를 막는다. 커스텀 스킴의 WebM은
        //    끝에서 play/seek만 해서는 멈춰 있을 수 있어 load로 다음 회차를 시작한다.
        // Retry only twice. An unsupported codec must eventually fail the pending renderer swap.
        let watchdog = """
        <script>(function(){
          var v=document.getElementsByTagName('video')[0];if(!v){return;}
          var attempts=0, scheduled=false, retryGeneration=0, failed=false, prepared=false;
          var schedule=window.__wapleDecodeTimer || window.setTimeout.bind(window);
          var deadline=Date.now()+20000;
          function post(type){try{window.webkit.messageHandlers.waple.postMessage({type:type});}catch(e){}}
          v.onloadeddata=function(){
            if(!failed && !v.error && v.readyState>=2 && v.videoWidth>0 && v.videoHeight>0){
              // NETWORK_NO_SOURCE may clear while a delayed retry is waiting.
              retryGeneration++;scheduled=false;
              if(!prepared){prepared=true;post('videoReady');}
            }
          };
          // A hidden WebM can stall at HAVE_METADATA even with preload=auto. Seeking inside
          // the first frame asks WebKit to decode without playing audio or advancing the clock.
          v.onseeked=v.onloadeddata;
          v.onerror=function(){
            if(failed || scheduled){return;}
            if(attempts>=2){failed=true;post('videoFailed');return;}
            scheduled=true;
            var generation=++retryGeneration;
            schedule(function(){
              if(generation!==retryGeneration || failed){return;}
              scheduled=false;v.load();
            },250 * Math.pow(2,attempts++));
          };
          v.onended=function(){try{v.load();var playback=v.play();if(playback){playback.catch(function(){});}}catch(e){}
          if(typeof window.wallpaperOnVideoEnded==='function'){window.wallpaperOnVideoEnded();}};
          // WebKit may park a hidden element in NETWORK_NO_SOURCE without dispatching error.
          // load() requests data even when autoplay is deferred until the candidate is presented.
          function inspect(){
            if(failed || prepared){return;}
            if(v.readyState>=2){v.onloadeddata();}
            if(prepared){return;}
            if(Date.now()>=deadline){failed=true;post('videoFailed');return;}
            if(!scheduled && (v.error || v.networkState===3)){v.onerror();}
            else if(v.readyState===1 && !v.seeking && v.currentTime===0){
              try{v.currentTime=0.001;}catch(e){}
            }
            if(!failed){schedule(inspect,500);}
          }
          if(v.error){v.onerror();}else if(v.readyState>=2){v.onloadeddata();}else{v.load();}
          schedule(inspect,500);
        })();</script>
        """
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <style>html,body{margin:0;width:100%;height:100%;background:#000;overflow:hidden}
        video{width:100%;height:100%;object-fit:\(objectFit)}</style></head>
        <body><video src="waple-asset://wallpaper/\(encoded)" autoplay\(mutedAttr) preload="auto" playsinline></video>\(volumeScript)\(rateScript)\(watchdog)</body></html>
        """
    }
}
