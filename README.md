# Artifacts

[![Mooncakes Version](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fmooncakes.io%2Fapi%2Fv0%2Fmanifest%2Fklaseca%2Fartifacts&query=version&prefix=v&label=mooncakes&color=d08700)](https://mooncakes.io/docs/klaseca/artifacts)

Use `klaseca/artifacts` to write setup commands that download a pinned SDK,
reuse it across builds, and copy runtime libraries next to your executable.

## Installation

From the directory containing your setup module's `moon.mod`, run

```sh
moon add klaseca/artifacts
```

The setup command runs on the Wasm backend, even when it prepares
dependencies for a native application.

## Install an SDK from a ZIP

This example prepares the Windows x64 development files for SDL 3.4.12.
You can run it on any supported host. It extracts the SDK without running
the Windows binaries.

In a standalone setup module, use this `moon.pkg` for the executable package.

```moonbit
import {
  "klaseca/artifacts",
  "moonbitlang/core/path",
}

pkgtype(kind: "executable")
```

Save the following as `main.mbt` next to `moon.pkg`.

```moonbit
///|
async fn main {
  let archive : @artifacts.Archive = {
    url: "https://github.com/libsdl-org/SDL/releases/download/release-3.4.12/SDL3-devel-3.4.12-VC.zip",
    sha256: "8793a153c7eba93b1eb8022fd2356383ec446b2584e43724a72ef68d682813ab",
    prefix: "SDL3-3.4.12",
  }
  let store = @artifacts.project_store("sdl-demo")
  let sdk = store.install(
    { "archive": archive.sha256, "arch": "x64" },
    {
      required: ["lib/x64/SDL3.lib", "lib/x64/SDL3.dll"],
      export_files: Some(["lib/x64/SDL3.dll"]),
    },
    async fn(output, _) { store.extract(archive, output) },
  )
  println(sdk.root.to_string())
  sdk.export_to(@path.Path("dist"))
}
```

Run the command from the module root.

```sh
moon run . --target wasm
```

The first run downloads the ZIP, verifies its SHA-256 digest, and extracts
the contents of `SDL3-3.4.12/` under `_build/.artifacts/sdl-demo`. The command
prints the SDK directory and copies only `SDL3.dll` to `dist/`.

Run it again to reuse the installation. The first argument to `install`
identifies the build. Include any inputs that change the result, such as
the archive digest, target architecture, or compiler options.

## Restore an SDK without downloading it again

If an installed file was edited, the presence checks in `required` may still
pass. To restore the files from the cached ZIP, change these two lines in
the example and keep the same arguments to `refresh`.

```diff
-  let store = @artifacts.project_store("sdl-demo")
-  let sdk = store.install(
+  let store = @artifacts.project_store("sdl-demo", offline=true)
+  let sdk = store.refresh(
```

Recovery fails if the cached ZIP is missing or its checksum is wrong.
After `moon clean`, run the original command with network access to repopulate
the cache.

## More examples

- [SDL setup](https://github.com/klaseca/sdl-mbt/tree/main/modules/sdl-setup)
  selects a release archive for the host or builds SDL with CMake.
- [Skia setup](https://github.com/klaseca/skia-mbt/tree/main/modules/skia-setup)
  builds a pinned source revision and exports the selected runtime.
