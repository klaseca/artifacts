///|
async fn zip_fixture(
  root : @path.Path,
  traversal~ : Bool = false,
) -> @artifacts.Archive {
  let zip = @zip.Archive()
  zip.insert("files/payload", b"verified")
  zip.insert("files/include/detail.h", b"transitive")
  zip.insert("files-other/README", b"outside the selected directory")
  if traversal {
    zip.insert("../../escaped", b"outside")
  }
  let bytes = @zip.write(zip)
  let archive = (root / "asset.zip").to_string()
  @fs.write_binary(archive, bytes)
  let path = archive
    .replace_all(old="\\", new="/")
    .replace_all(old=" ", new="%20")
  let leading_slash = if @async.platform is Windows { "/" } else { "" }
  {
    url: "file://\{leading_slash}\{path}",
    sha256: @crypto.bytes_to_hex_string(@crypto.sha256(bytes)),
    prefix: "files",
  }
}

///|
async fn install(
  store : @artifacts.Store,
  archive : @artifacts.Archive,
  reinstall~ : Bool = false,
) -> @artifacts.Artifact {
  let run = if reinstall {
    @artifacts.Store::refresh
  } else {
    @artifacts.Store::install
  }
  run(
    store,
    { "archive": archive.sha256 },
    { required: ["payload"], export_files: None, },
    async fn(prefix, _) { store.extract(archive, prefix) },
  )
}

///|
async test "preparing another SDK or failing an update preserves the selected installation" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-selection-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let host = @artifacts.host()
  let first = @artifacts.Store(root, "first", selection=(host, "version-1"))
  let second = @artifacts.Store(root, "second", selection=(host, "other"))
  let archive = zip_fixture(root)
  let original = install(first, archive)
  assert_eq(@fs.readdir(original.root.to_string(), sort=true), [
    "include", "payload",
  ])
  let filename = @path.Path("selection-\{host.target}.json")
  let selection = (first.root / filename).to_string()
  let saved = @fs.read_text(selection)
  ignore(install(second, archive))
  let rejected = try {
    ignore(
      first.install(
        { "invalid": true },
        { required: ["missing"], export_files: None, },
        async fn(output, _) { @fs.mkdir(output.to_string()) },
      ),
    )
    false
  } catch {
    Failure(message) => message.contains("missing")
    _ => false
  }
  assert_true(rejected)
  assert_eq(@fs.read_text(selection), saved)
  let cached = @artifacts.Store(root, "first", offline=true)
  let reused = cached.install(
    { "archive": archive.sha256 },
    { required: ["payload"], export_files: None, },
    (_, _) => fail("cached installation should be reused"),
  )
  assert_eq(reused.root, original.root)
  let fresh = cached.refresh(
    { "archive": archive.sha256 },
    { required: ["payload"], export_files: None, },
    async fn(prefix, _) { cached.extract(archive, prefix) },
  )
  assert_true(fresh.root != original.root)
  assert_eq(install(cached, archive).root, fresh.root)
  assert_eq(cached.selected(host, "version-1").root, original.root)
  let updated = @artifacts.Store(
    root,
    "first",
    selection=(host, "version-2"),
    offline=true,
  )
  assert_eq(install(updated, archive).root, fresh.root)
  assert_true(@fs.read_text(selection).contains("version-2"))
  assert_true(
    @fs.read_text((second.root / filename).to_string()).contains("other"),
  )
}

///|
async test "exporting the selection uses its recorded layout" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-export-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let host = @artifacts.host()
  let store = @artifacts.Store(
    root,
    "demo",
    selection=(host, "sdk"),
    offline=true,
  )
  let layout : @artifacts.Layout = {
    required: ["bin/runtime"],
    export_files: Some(["bin/runtime"]),
  }
  let artifact = store.install({ "build": "source" }, layout, async fn(
    prefix,
    _,
  ) {
    let bin = prefix / "bin"
    @fs.mkdir(bin.to_string(), recursive=true)
    @fs.write_text((bin / "runtime").to_string(), "built from source")
  })
  assert_eq(store.selected(host, "sdk").root, artifact.root)
  let selection = (store.root / @path.Path("selection-\{host.target}.json")).to_string()
  let saved = @fs.read_text(selection)
  assert_true(
    @json.parse(saved) is { "schema_version": 1, "sdk_version": "sdk", .. },
  )
  let selected = store.selected(host, "sdk")
  let dist = root / "dist"
  selected.export_to(dist)
  assert_eq(@fs.read_text((dist / "runtime").to_string()), "built from source")
  assert_eq(@fs.read_text(selection), saved)
}

///|
async test "offline reinstall restores unchecked headers without scanning on reuse" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-repair-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let archive = zip_fixture(root)
  let original = install(@artifacts.Store(root, "demo"), archive)
  @fs.remove((original.root / "include" / "detail.h").to_string())
  @fs.remove((root / "asset.zip").to_string())
  let offline = @artifacts.Store(root, "demo", offline=true)
  assert_eq(install(offline, archive).root, original.root)
  let repaired = install(offline, archive, reinstall=true)
  assert_true(repaired.root != original.root)
  assert_eq(@fs.read_text((original.root / "payload").to_string()), "verified")
  assert_eq(
    @fs.read_text((repaired.root / "include" / "detail.h").to_string()),
    "transitive",
  )
  assert_eq(@fs.read_text((repaired.root / "payload").to_string()), "verified")
}

///|
async test "corrupted cached archives cannot be installed" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-checksum-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let store = @artifacts.Store(root, "demo", offline=true)
  let archive = zip_fixture(root)
  let downloads = store.root / "downloads"
  @fs.mkdir(downloads.to_string(), recursive=true)
  @fs.write_text(
    (downloads / @path.Path("\{archive.sha256}.zip")).to_string(),
    "corrupted",
  )
  let rejected = try {
    ignore(install(store, archive))
    false
  } catch {
    Failure(message) => message.contains("Cached archive checksum mismatch")
    _ => false
  }
  assert_true(rejected)
  assert_true(!@fs.exists((store.root / "installed").to_string()))
  ignore(install(@artifacts.Store(root, "demo"), archive))
  ignore(store.fetch(archive))
}

///|
async test "archive traversal cannot publish an artifact or leave a partial installation" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-traversal-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let store = @artifacts.Store(root, "demo")
  let archive = zip_fixture(root, traversal=true)
  let rejected = try {
    ignore(install(store, archive))
    false
  } catch {
    Failure(message) =>
      message.contains("Archive entry escapes its extraction directory")
    _ => false
  }
  assert_true(rejected)
  let store_root = store.root
  assert_true(@fs.readdir((store_root / "staging").to_string()).is_empty())
  assert_true(!@fs.exists((store_root / "installed").to_string()))
}

///|
async test "repair publishes independently of a locked, corrupt selection" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-locked-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let host = @artifacts.host()
  let store = @artifacts.Store(root, "demo", selection=(host, "1"))
  let archive = zip_fixture(root)
  let original = install(store, archive)
  let file = (original.root / "payload").to_string()
  @fs.write_text(file, "tampered")
  let handle = @fs.open(file, mode=ReadOnly)
  defer handle.close()
  assert_eq(store.selected(host, "1").root, original.root)
  let repaired = install(store, archive, reinstall=true)
  assert_true(original.root != repaired.root)
  assert_eq(@fs.read_text(file), "tampered")
  assert_eq(
    @fs.read_text((original.root / "include" / "detail.h").to_string()),
    "transitive",
  )
  assert_eq(store.selected(host, "1").root, repaired.root)
  assert_eq(install(store, archive).root, repaired.root)
}

///|
async test "failed group export restores earlier files" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-group-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let dist = root / "dist"
  let sdk = root / "sdk"
  @fs.mkdir((dist / "b").to_string(), recursive=true)
  @fs.mkdir(sdk.to_string())
  @fs.write_text((dist / "a").to_string(), "old")
  for name in ["a", "b", "c"] {
    @fs.write_text((sdk / @path.Path(name)).to_string(), "new")
  }
  let layout : @artifacts.Layout = {
    required: ["a"],
    export_files: Some(["a", "c", "b"]),
  }
  let artifact = layout.inspect(sdk)
  let rejected = try {
    artifact.export_to(dist)
    false
  } catch {
    Failure(_) => true
    error => raise error
  }
  assert_true(rejected)
  assert_eq(@fs.read_text((dist / "a").to_string()), "old")
  assert_eq(@fs.readdir(dist.to_string(), sort=true), ["a", "b"])
  @fs.remove((dist / "b").to_string())
  artifact.export_to(dist)
  assert_eq(@fs.read_text((dist / "a").to_string()), "new")
  assert_eq(@fs.read_text((dist / "b").to_string()), "new")
}

///|
async test "missing required files still trigger repair" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-required-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let archive = zip_fixture(root)
  let store = @artifacts.Store(root, "demo")
  let original = install(store, archive)
  @fs.remove((original.root / "payload").to_string())
  let repaired = install(store, archive)
  assert_true(repaired.root != original.root)
  assert_eq(@fs.read_text((repaired.root / "payload").to_string()), "verified")
}

///|
async fn test_build(
  store : @artifacts.Store,
  refresh~ : Bool = false,
  reinstall~ : Bool = false,
  broken~ : Bool = false,
) -> @artifacts.Artifact {
  let recipe : Json = { "target": "test" }
  let layout : @artifacts.Layout = { required: ["lib"], export_files: None, }
  async fn restore(work : @path.Path, output : @path.Path) -> Unit {
    @fs.mkdir(output.to_string())
    if !broken {
      @artifacts.copy_file(work / "built", output / "lib")
    }
  }
  if reinstall {
    return store.reinstall_build(@artifacts.cache_key(recipe), layout, restore)
  }
  let run = if refresh {
    @artifacts.Store::refresh_build
  } else {
    @artifacts.Store::install_build
  }
  run(store, recipe, layout, async fn(work, output, _) {
    @fs.mkdir(work.to_string(), recursive=true)
    @fs.write_text(
      (work / "built").to_string(),
      if refresh {
        "fresh"
      } else {
        "initial"
      },
    )
    restore(work, output)
  })
}

///|
async test "reinstall uses the last published build and preserves it on failure" {
  let root = @path.Path(@fs.tmpdir(prefix="artifacts-work-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let store = @artifacts.Store(root, "demo", offline=true)
  let original = test_build(store)
  let refreshed = test_build(store, refresh=true)
  assert_true(original.root != refreshed.root)
  let failed = try {
    ignore(test_build(store, refresh=true, broken=true))
    false
  } catch {
    Failure(_) => true
    error => raise error
  }
  assert_true(failed)
  assert_eq(test_build(store).root, refreshed.root)
  for _ in 0..<2 {
    let restored = test_build(store, reinstall=true)
    assert_true(restored.root != refreshed.root)
    assert_eq(@fs.read_text((restored.root / "lib").to_string()), "fresh")
  }
}
