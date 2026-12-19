use "backpressure"
use "files"
use "process"

class val FetchPage
  """
  A fetch page request containing URL, offset, and limit parameters.
  """
  let url: String
  let offset: USize
  let limit: USize

  new val create(url': String, offset': USize = 0, limit': USize = 15_000) =>
    url = url'
    offset = offset'
    limit = limit'

class val ChromiumFetchPage
  """
  A headless Chromium render request with URL, offset, and limit.
  """
  let url: String
  let offset: USize
  let limit: USize

  new val create(url': String, offset': USize = 0, limit': USize = 15_000) =>
    url = url'
    offset = offset'
    limit = limit'

type FetchKind is (FetchPage | ChromiumFetchPage)

primitive CurlRunner
  """
  Runs curl processes for fast static web page fetching.
  """
  fun run(
    auth: AmbientAuth,
    mcp: PonyWebMCP tag,
    id_val: ReqId,
    kind: FetchPage)
    : Bool
  =>
  """
  Executes a curl request to fetch a static web page.
  """
    let curl = FilePath(FileAuth(auth), "/usr/bin/curl")
    let notify = recover iso ProcessFetchNotify(mcp, id_val, kind) end
    let args: Array[String] val =
      recover val
        [ "curl"; "-sL"; "--proto"; "=http,https"; "--max-time"; "15"
          "-A"; "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"
          kind.url ]
      end

    match \exhaustive\ StartProcess(
      StartProcessAuth(auth),
      ApplyReleaseBackpressureAuth(auth),
      consume notify,
      curl,
      args,
      recover val Array[String] end)
    | let pm: ProcessMonitor =>
      pm.done_writing()
      true
    | let err: ProcessError =>
      false
    end

primitive ChromiumRunner
  """
  Runs headless Chromium to render JS-heavy pages and dump the DOM.
  """
  fun run(
    auth: AmbientAuth,
    mcp: PonyWebMCP tag,
    id_val: ReqId,
    kind: ChromiumFetchPage)
    : Bool
  =>
    match \exhaustive\ _resolve_chromium(FileAuth(auth))
    | None => false
    | let exe: FilePath =>
      let notify = recover iso ProcessFetchNotify(mcp, id_val, kind) end
      let args: Array[String] val =
        recover val
          [ exe.path
            "--headless=new"
            "--dump-dom"
            "--no-sandbox"
            "--disable-gpu"
            "--disable-dev-shm-usage"
            "--timeout=15000"
            kind.url ]
        end

      match \exhaustive\ StartProcess(
        StartProcessAuth(auth),
        ApplyReleaseBackpressureAuth(auth),
        consume notify,
        exe,
        args,
        recover val Array[String] end)
      | let pm: ProcessMonitor =>
        pm.done_writing()
        true
      | let err: ProcessError =>
        false
      end
    end

  fun _resolve_chromium(file_auth: FileAuth): (FilePath | None) =>
    let candidates: Array[String] val =
      [ "/usr/bin/chromium"
        "/usr/bin/chromium-browser"
        "/usr/bin/google-chrome"
        "/usr/bin/google-chrome-stable"
        "/snap/bin/chromium"
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" ]

    for path in candidates.values() do
      let fp = FilePath(file_auth, path)
      if fp.exists() then
        return fp
      end
    end
    None

class ProcessFetchNotify is ProcessNotify
  """
  Handles stdout from curl or headless Chromium processes.
  """
  let _mcp: PonyWebMCP tag
  let _id_val: ReqId
  let _kind: FetchKind
  var _out: String iso = recover iso String end

  new iso create(mcp: PonyWebMCP tag, id_val: ReqId, kind: FetchKind) =>
    _mcp = mcp
    _id_val = id_val
    _kind = kind

  fun ref stdout(process: ProcessMonitor ref, data: Array[U8] iso) =>
    _out.append(consume data)

  fun ref dispose(process: ProcessMonitor ref, status: ProcessExitStatus) =>
    let code: I32 =
      match status
      | let e: Exited => e.exit_code()
      else -1
      end
    let body: String val = _out = recover iso String end
    if code == 0 then
      match \exhaustive\ _kind
      | let p: FetchPage =>
        _mcp.deliver_fetch_result(_id_val, body, p.offset, p.limit)
      | let cp: ChromiumFetchPage =>
        _mcp.deliver_fetch_result(_id_val, body, cp.offset, cp.limit)
      end
    else
      _mcp.deliver_fetch_error(_id_val, code)
    end

