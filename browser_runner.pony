use "backpressure"
use "files"
use "process"

class val FetchPage
  """
  A fetch page request containing URL, offset, and limit parameters.
  `auth`, when set, is a bearer token sent as an Authorization header;
  callers set it only for trusted hosts (api.github.com).
  """
  let url: String
  let offset: USize
  let limit: USize
  let auth: (String val | None)
  let format: String val

  new val create(
    url': String,
    offset': USize = 0,
    limit': USize = 15_000,
    auth': (String val | None) = None,
    format': String val = "markdown")
  =>
    url = url'
    offset = offset'
    limit = limit'
    auth = auth'
    format = format'

class val ChromiumFetchPage
  """
  A headless Chromium render request with URL, offset, and limit.
  """
  let url: String
  let offset: USize
  let limit: USize
  let format: String val

  new val create(
    url': String,
    offset': USize = 0,
    limit': USize = 15_000,
    format': String val = "markdown")
  =>
    url = url'
    offset = offset'
    limit = limit'
    format = format'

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
    // curl sends the page body to stderr (--output) and the final HTTP
    // status code to stdout (--write-out), keeping status out of content.
    let args = _curl_args(kind)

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

  fun tag _curl_args(kind: FetchPage): Array[String] val =>
    """
    Build the curl argv. With auth, the token goes out as a bearer
    header; --max-redirs bounds redirect re-sends of that header
    (redirect targets still stay https per --proto-redir).
    """
    let a: Array[String val] iso = recover Array[String val] end
    a.push("curl")
    a.push("-sL")
    a.push("--proto"); a.push("=http,https")
    a.push("--max-time"); a.push("15")
    a.push("-A"); a.push(_user_agent())
    match kind.auth
    | let t: String val =>
      a.push("-H"); a.push("Authorization: Bearer " + t)
      a.push("--max-redirs"); a.push("5")
    | None => None
    end
    a.push("--output"); a.push("/dev/stderr")
    a.push("--write-out"); a.push("%{http_code}")
    a.push(kind.url)
    consume a

  fun tag _user_agent(): String val =>
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"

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
  Handles output from curl or headless Chromium.

  curl (FetchPage): the HTTP status arrives on stdout via --write-out and
  the body on stderr via --output, so a 4xx/5xx response surfaces as an
  error with an excerpt instead of being served as page content.

  Chromium: the DOM dump arrives on stdout; stderr is browser chatter.
  """
  let _mcp: PonyWebMCP tag
  let _id_val: ReqId
  let _kind: FetchKind
  var _body: String iso = recover String end
  var _status: String iso = recover String end

  new iso create(mcp: PonyWebMCP tag, id_val: ReqId, kind: FetchKind) =>
    _mcp = mcp
    _id_val = id_val
    _kind = kind

  fun ref stdout(process: ProcessMonitor ref, data: Array[U8] iso) =>
    match \exhaustive\ _kind
    | let p: FetchPage => _status.append(consume data)
    | let cp: ChromiumFetchPage => _body.append(consume data)
    end

  fun ref stderr(process: ProcessMonitor ref, data: Array[U8] iso) =>
    match \exhaustive\ _kind
    | let p: FetchPage => _body.append(consume data)
    | let cp: ChromiumFetchPage => None
    end

  fun ref dispose(process: ProcessMonitor ref, status: ProcessExitStatus) =>
    let exit: I32 =
      match status
      | let e: Exited => e.exit_code()
      else -1
      end
    let body: String val = _body = recover String end
    (let http, let have_http) = _parse_http(_status = recover String end)
    match \exhaustive\ _kind
    | let p: FetchPage =>
      if (not have_http) or (exit != 0) then
        let detail =
          if body.size() > 0 then _excerpt(body)
          else "curl exited " + exit.string()
          end
        _mcp.deliver_fetch_http_error(_id_val, http, detail)
      elseif (http >= 200) and (http < 400) then
        _mcp.deliver_fetch_result(_id_val, p.url, body, p.offset,
          p.limit, p.format)
      else
        _mcp.deliver_fetch_http_error(_id_val, http, _excerpt(body))
      end
    | let cp: ChromiumFetchPage =>
      if exit == 0 then
        _mcp.deliver_fetch_result(_id_val, cp.url, body, cp.offset,
          cp.limit, cp.format)
      else
        _mcp.deliver_fetch_error(_id_val, exit)
      end
    end

  fun tag _parse_http(text: String val): (I64, Bool) =>
    try
      (text.trim().i64()?, true)
    else
      (0, false)
    end

  fun tag _excerpt(body: String val): String val =>
    let cut = body.trim()
    if cut.size() > 300 then cut.substring(0, 300) + "..." else cut end

