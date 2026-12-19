use "json"

type ReqId is (I64 | String | None)

actor PonyWebMCP
  """
  The main MCP server actor handling JSON-RPC requests.
  """
  let _env: Env

  new create(env: Env) =>
    _env = env

  be handle_line(line: String) =>
  """
  Handles an incoming JSON-RPC request line from stdin.
  """
    let trimmed = line.clone()
    trimmed.strip()
    if trimmed.size() == 0 then return end

    try
      let obj =
        match JSONParser.parse(trimmed.clone())
        | let o: JSONObject => o
        else error end
      let method = obj("method")? as String
      let id_val: ReqId =
        try
          obj("id")? as I64
        else
          try obj("id")? as String else None end
        end

      // Ignore JSON-RPC notifications (e.g., notifications/initialized)
      match id_val
      | None =>
        if method.at("notifications/", 0) then
          return
        end
      end

      match method
      | "server/discover" =>
        _send_response(id_val, _make_initialize_response("2026-07-28"))
      | "initialize" =>
        _send_response(id_val, _make_initialize_response("2025-11-25"))
      | "tools/list" =>
        _send_response(id_val, _make_tools_list_response())
      | "tools/call" =>
        let params = obj("params")? as JSONObject
        let tool_name = params("name")? as String
        let args = params("arguments")? as JSONObject
        match tool_name
        | "fetch" => _handle_fetch(id_val, args)?
        | "browser_fetch" => _handle_browser_fetch(id_val, args)?
        else _send_error(id_val, -32601, "Method not found: " + tool_name)
        end
      else _send_error(id_val, -32601, "Method not found: " + method)
      end
    else
      _send_error(None, -32700, "Parse error")
    end

  be deliver_fetch_result(
    id_val: ReqId,
    body: String val,
    offset: USize = 0,
    limit: USize = 15_000)
  =>
  """
  Delivers fetch results to the client with title and cleaned content.
  """
    let title = HTMLCleaner.extract_title(body.clone())
    (let cleaned, let total, let has_more) =
      HTMLCleaner.strip_html_chunk(consume body, offset, limit)
    let header =
      if title.size() > 0 then
        "Title: " + title + "\nTotal-Chars: " + total.string() +
        "\nHas-More: " + has_more.string() + "\n\n"
      else
        ""
      end
    let text_item = JSONObject
      .update("type", "text")
      .update("text", header + cleaned)
    let result = JSONObject.update("content", JSONArray.push(text_item))
    _send_response(id_val, result)

  be deliver_fetch_error(id_val: ReqId, code: I32) =>
    _send_error(id_val, -32603, "Fetch failed with exit code: " + code.string())

  be deliver_fetch_http_error(id_val: ReqId, http: I64, detail: String val) =>
    _send_error(
      id_val,
      -32603,
      "HTTP " + http.string() + " -- " + detail)

  fun _get_usize_arg(args: JSONObject, key: String, default: USize): USize =>
    try
      match args(key)?
      | let i: I64 => if i >= 0 then i.usize() else default end
      else default
      end
    else default
    end

  fun _make_initialize_response(version: String): JSONObject =>
    let capabilities = JSONObject.update("tools", JSONObject)
    let server_info = JSONObject
      .update("name", "PonyWebMCP")
      .update("version", "0.6.0")
    JSONObject
      .update("protocolVersion", version)
      .update("capabilities", capabilities)
      .update("serverInfo", server_info)

  fun _make_tools_list_response(): JSONObject =>
    let url_prop = JSONObject
      .update("type", "string")
      .update("description", "URL to fetch")
    let offset_prop = JSONObject
      .update("type", "integer")
      .update("description", "Character offset for pagination")
      .update("default", I64(0))
    let limit_prop = JSONObject
      .update("type", "integer")
      .update("description", "Maximum characters to return")
      .update("default", I64(15000))

    let props = JSONObject
      .update("url", url_prop)
      .update("offset", offset_prop)
      .update("limit", limit_prop)
    let input_schema = JSONObject
      .update("type", "object")
      .update("properties", props)
      .update("required", JSONArray.push("url"))

    let fetch_tool = JSONObject
      .update("name", "fetch")
      .update("description", "Fetch web page via curl, return cleaned text; HTTP 4xx/5xx responses surface as errors, not content")
      .update("inputSchema", input_schema)

    let browser_tool = JSONObject
      .update("name", "browser_fetch")
      .update("description", "Render page using headless Chromium")
      .update("inputSchema", input_schema)

    let tools = JSONArray
      .push(fetch_tool)
      .push(browser_tool)
    JSONObject.update("tools", tools)

  fun _handle_fetch(id_val: ReqId, args: JSONObject) ? =>
    let url = args("url")? as String
    if not (url.at("http://", 0) or url.at("https://", 0)) then
      _send_error(
        id_val,
        -32602,
        "Invalid URL: must start with http:// or https://")
      return
    end
    let offset = _get_usize_arg(args, "offset", 0)
    let limit = _get_usize_arg(args, "limit", 15_000)
    let kind = FetchPage(url, offset, limit)
    if not CurlRunner.run(_get_auth(), this, id_val, kind) then
      _send_error(id_val, -32603, "Failed to start curl process")
    end

  fun _handle_browser_fetch(id_val: ReqId, args: JSONObject) ? =>
    let url = args("url")? as String
    if not (url.at("http://", 0) or url.at("https://", 0)) then
      _send_error(
        id_val,
        -32602,
        "Invalid URL: must start with http:// or https://")
      return
    end
    let offset = _get_usize_arg(args, "offset", 0)
    let limit = _get_usize_arg(args, "limit", 15_000)
    let kind = ChromiumFetchPage(url, offset, limit)
    if not ChromiumRunner.run(_get_auth(), this, id_val, kind) then
      _send_error(id_val, -32603, "Failed to start Chromium process")
    end

  fun _send_response(id_val: ReqId, result: JSONObject) =>
    let response = JSONObject
      .update("jsonrpc", "2.0")
      .update("id", _id_to_json(id_val))
      .update("result", result)
    _env.out.print(JSONPrinter.print(response))

  fun _send_error(id_val: ReqId, code: I32, message: String) =>
    let error_obj = JSONObject
      .update("code", code.i64())
      .update("message", message)
    let response = JSONObject
      .update("jsonrpc", "2.0")
      .update("id", _id_to_json(id_val))
      .update("error", error_obj)
    _env.out.print(JSONPrinter.print(response))

  fun _id_to_json(id_val: ReqId): JSONValue =>
    match \exhaustive\ id_val
    | let i: I64 => i
    | let s: String => s
    | None => None
    end

  fun _get_auth(): AmbientAuth => _env.root

