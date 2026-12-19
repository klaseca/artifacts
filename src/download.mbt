///|
fn digest_text(text : String) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode(text)))
}

///|
async fn digest_file(path : @path.Path) -> String {
  let file = @fs.open(path.to_string(), mode=ReadOnly)
  defer file.close()
  let hash = @crypto.SHA256::new()
  while file.read() is Some(bytes) {
    hash.update(bytes)
  }
  @crypto.bytes_to_hex_string(hash.finalize())
}

///|
pub async fn Store::fetch(
  self : Store,
  archive : Archive,
  extension~ : String = "zip",
) -> @path.Path {
  guard archive.sha256.length() == 64 &&
    archive.sha256
    .iter()
    .all(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) else {
    fail("Catalog SHA256 must contain exactly 64 lowercase hex characters")
  }
  let downloads = self.root / "downloads"
  @fs.mkdir(downloads.to_string(), recursive=true, allow_existing=true)
  guard !extension.is_empty() &&
    extension.iter().all(c => (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) else {
    fail("Invalid archive extension: \{extension}")
  }
  let filename = "\{archive.sha256}.\{extension}"
  let destination = downloads / @path.Path(filename)
  if @fs.exists(destination.to_string()) {
    if digest_file(destination) == archive.sha256 {
      return destination
    }
    if self.offline {
      fail("Cached archive checksum mismatch: \{destination}")
    }
  }
  let url = if archive.url.has_prefix("file://") {
    guard @url.Url::try_parse(archive.url) is Some(url) else {
      fail("Invalid file URL")
    }
    url
  } else {
    download_url(archive.url)
  }
  // Only the request needs the signed query. Never log the original URL.
  let source = if url.protocol() == "file:" {
    "local archive"
  } else {
    url.origin() + url.pathname()
  }
  guard !self.offline else { fail("Offline: archive is not cached: \{source}") }
  let temporary = downloads / @path.Path("\{filename}.\{nonce()}.part")
  defer @async.protect_from_cancel(() => {
    @fs.remove(temporary.to_string(), allow_missing=true)
  })
  report("Downloading \{source}")
  @async.with_timeout(600000, () => download(url, temporary))
  guard digest_file(temporary) == archive.sha256 else {
    fail("Downloaded archive checksum mismatch: \{source}")
  }
  @fs.rename(temporary.to_string(), destination.to_string(), replace=true)
  destination
}

///|
fn proxy_from_url(value : String) -> @http.Proxy raise {
  guard @url.Url::try_parse(value) is Some(url) &&
    url.protocol() is ("http:" | "https:") else {
    fail("Invalid HTTP or HTTPS proxy URL")
  }
  if url.username().is_empty() && url.password().is_empty() {
    return @http.Proxy(url.origin())
  }
  @http.Proxy(
    url.origin(),
    username=@percent.decode(url.username()),
    password=@percent.decode(url.password()),
  )
}

///|
fn request_proxy(url : @url.Url) -> @http.Proxy? raise {
  let host = url.hostname()
  let authority = if url.port().is_empty() { "\{host}:443" } else { url.host() }
  let no_proxy = @env.get_env_var("no_proxy").unwrap_or(
    @env.get_env_var("NO_PROXY").unwrap_or(""),
  )
  for item in no_proxy.split(",") {
    let item = item.trim().trim_start(chars=".").to_lower().to_owned()
    if item.is_empty() {
      continue
    }
    if item == "*" ||
      host == item ||
      authority == item ||
      host.has_suffix(".\{item}") ||
      authority.has_suffix(".\{item}") {
      return None
    }
  }
  for key in ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"] {
    if @env.get_env_var(key) is Some(value) && !value.is_empty() {
      return Some(proxy_from_url(value))
    }
  }
  None
}

///|
fn download_url(value : String, base? : @url.Url) -> @url.Url raise {
  guard @url.Url::try_parse(value, base?) is Some(url) else {
    fail("Invalid download URL")
  }
  guard url.protocol() == "https:" else { fail("Downloads must use HTTPS") }
  guard url.username().is_empty() && url.password().is_empty() else {
    fail("Download URLs cannot contain credentials")
  }
  url.set_hash("")
  url
}

///|
fn file_url_to_path(url : @url.Url) -> String raise {
  guard url.hostname() is ("" | "localhost") else {
    fail("file:// downloads must refer to the local machine")
  }
  let path = @percent.decode(url.pathname())
  if @async.platform is Windows &&
    path.replace_all(old="\\", new="/").has_prefix("//") {
    fail("file:// downloads must refer to the local machine")
  }
  if @async.platform is Windows &&
    path.length() >= 3 &&
    path[0] == '/' &&
    path[2] == ':' {
    return path[1:].to_owned()
  }
  path
}

///|
async fn download(url : @url.Url, destination : @path.Path) -> Unit {
  let output = @fs.open(
    destination.to_string(),
    mode=WriteOnly,
    create_mode=CreateNew,
  )
  defer output.close()
  if url.protocol() == "file:" {
    let input = @fs.open(file_url_to_path(url), mode=ReadOnly)
    defer input.close()
    output.write_reader(input)
    return
  }
  let mut current = url
  for _ in 0..<10 {
    let proxy = request_proxy(current)
    let (header, connection) = @http.get_stream(
      current.href(),
      headers={
        "User-Agent": "moonbit-artifacts",
        "Accept": "application/octet-stream",
      },
      proxy?,
    )
    defer connection.close()
    if header.code is (301 | 302 | 303 | 307 | 308) {
      guard header.headers.get(@http.CaseInsensitiveString("location"))
        is Some(location) else {
        fail("Download redirect has no Location header")
      }
      current = download_url(location, base=current)
      continue
    }
    guard header.code == 200 else {
      fail("Artifact download returned HTTP \{header.code}")
    }
    output.write_reader(connection)
    return
  }
  fail("Too many download redirects")
}
