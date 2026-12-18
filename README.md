# aosp-nav.nvim

[![CI](https://img.shields.io/badge/CI-lua_tests-blue.svg)](.github/workflows/ci.yml)
![License](https://img.shields.io/badge/license-MIT-green.svg)

Go-to-definition, completion and references across Java and Kotlin modules in an **AOSP checkout** (`frameworks/base`, `packages/modules/*`, system_server services), plus C/C++ through clangd. Add a short LazyVim spec, open a file in the tree, and navigation works — no manual classpath setup.

The Neovim counterpart of [aosp-nav-vscode](https://github.com/yksnian/aosp-nav-vscode): same jar-selection rules, interoperable Kotlin classpath channel.

## What you get

- AOSP roots are detected automatically and jdt.ls is configured for you. Cross-module jumps land in real `.java` / `.kt` sources instead of decompiled jars.
- An unbuilt tree can be opened, but navigation is limited to part of the sources; a build upgrades it automatically.
- C/C++ files get real compile flags through clangd; Kotlin works out of the box.
- Non-AOSP projects are untouched.
- The statusline shows `AOSP:<n>` (jar count) once ready, or `AOSP:src` before a build.

## Requirements

- Neovim ≥ 0.9; ≥ 0.11 for clangd's native `cmd` hook (older versions use `on_new_config`)
- A jdt.ls client: [nvim-jdtls](https://github.com/mfussenegger/nvim-jdtls) (LazyVim's java extra) or any setup starting jdt.ls with `name = "jdtls"`
- JDK 25 or newer to run jdt.ls (independent of the JDK your AOSP sources target)
- Optional C/C++: clangd via [nvim-lspconfig](https://github.com/neovim/nvim-lspconfig) — the checkout's prebuilt clangd is preferred, one on `PATH` is fallback
- **An AOSP checkout with build outputs** — this is the normal, expected setup. Without `out/` the plugin still runs, but navigation is limited across all three languages (see [Without build outputs](#without-build-outputs-source-only)).
- Kotlin is on by default and can be disabled in the config

For a large tree, add `-Xmx8g` in your own jdtls config; the plugin never sets JVM heap or vmargs.

## Install (LazyVim)

Add `lua/plugins/aosp-nav.lua`:

```lua
-- lua/plugins/aosp-nav.lua
return {
  {
    "yksnian/aosp-nav.nvim",
    opts = {},                     -- configuration values only
    -- The plugin owns all hooks and workarounds.
    -- Keep `require` inside callbacks: lazy.nvim parses spec files before
    -- the plugin directory enters the runtime path.
    specs = {
      { "mfussenegger/nvim-jdtls", optional = true,
        opts = function(_, opts) require("aosp-nav").jdtls_opts(opts) end },
      { "neovim/nvim-lspconfig", optional = true,
        opts = function(_, opts) require("aosp-nav").lspconfig_opts(opts) end },
      { "nvimtools/none-ls.nvim", optional = true,
        opts = function(_, opts) require("aosp-nav").none_ls_opts(opts) end },
    },
  },
}
```

That is the whole setup. If you installed from a local `dir` path before, remove that entry and run `:Lazy clean` once.

### Without lazy.nvim

Call `setup()` once before any LSP starts, and apply the same helpers to the config tables you already pass to each server:

```lua
local aosp_nav = require("aosp-nav")
aosp_nav.setup({})

local config = ...                                    -- your jdtls config
aosp_nav.jdtls_opts(config)
require("jdtls").start_or_attach(config)

aosp_nav.lspconfig_opts(lspconfig_opts)               -- your lspconfig opts table
aosp_nav.none_ls_opts(none_ls_opts)                   -- your none-ls opts table
```

## Configuration

Most values are derived from the tree, so `opts = {}` is usually enough:

```lua
require("aosp-nav").setup({
  enabled = true,
  android_root = nil,           -- nil = auto-detect; or a path fragment such as "google/aosp"
  scope = "auto",               -- compat window scope ("auto" | "tree")
  aggregate_modules = {},       -- e.g. { "vendor/bundle", { path = "vendor/bundle", checkout = "google/aosp" } }
  exclude = { jars = {}, paths = {}, globs = {} },   -- extra jar filters (also applied to the closure)
  source_roots = {},            -- extra source directories
  kotlin = { enabled = true },
  cpp = { enabled = true },
  log_level = "info",
})
```

| Option | Default | Type | Meaning |
| --- | --- | --- | --- |
| `android_root` | `nil` | `string` | Checkout anchor for jar/index/cache. Either an absolute path or a **relative path fragment** such as `"google/aosp"` — the fragment is matched against the document, cwd and built-subtree tails, so no machine-specific prefix is needed. Omit to auto-detect. It never becomes the jdt.ls `root_dir`. |
| `aggregate_modules` | `{}` | list of `string` or `{ path = string, checkout = string? }` | Directories that hold several independent `.git` repos but must be treated as ONE module. Strings are directories; the table form additionally pins the checkout that owns them. Relative paths (including the `checkout` field) are path fragments resolved against the detected tree; entries are canonicalized at setup, deduplicated and matched most-specific-first. |

- Two default rules for the jdt.ls `root_dir`: **opening from the AOSP checkout top uses that checkout as the root** (root window), and **opening from anywhere else — another directory or the history picker — uses the nearest `.git` project directory** of the file's canonical (realpath) path. It is never lifted to a common ancestor, so a sibling checkout (e.g. `other/sibling`) never borrows another checkout's classpath. Set `aggregate_modules` to opt a directory such as `vendor/bundle` (which contains `.git` repos under `frameworks/base`, `build/core`, `drony`, ...) into a single module instead; its real `java/` and `kotlin/` roots are discovered by a bounded walk.
- **Parallel checkouts:** when one coarse `.repo` ancestor hosts several independently built trees, auto-detection cannot tell which checkout owns the build outputs. Set `android_root` to a fragment like `"google/aosp"` (or an absolute path) to name the one you want — no machine-specific prefix, no ambiguity warning. Otherwise a deterministic candidate is chosen and a warning is logged.
- **Parallel checkouts plus a deeply linked vendor tree (recommended):** pin the checkout with `android_root = "google/aosp"` and register the whole external tree with `aggregate_modules = { "vendor/bundle" }`. When a bundle is linked several levels into the checkout and holds modules such as `packages/modules/Wifi` that have no `.git` of their own, treating the bundle as one aggregate is the most stable setup: every repo under it shares one jdt.ls workspace with its real `java/` roots injected, so jumps inside the bundle land in editable sources while jumps outside it resolve through jars. Without an aggregate, a file with no `.git` falls back to the link target as its module root and only its own module's sources are injected.
- `scope` is a compatibility key for the jdt.ls root: `"auto"` keeps the two defaults above; `"tree"` forces the checkout top for in-checkout files regardless of cwd. A checkout-top cwd never claims a document whose canonical URI is outside the checkout, because jdt.ls only indexes files covered by its workspace folder.
- `scope = "auto"` (default) derives the window scope from your cwd / current file and pins it on first use — light when you work inside one module.
- `scope = "tree"` always uses the whole checkout for the window scope — steadier when you jump between modules or open files from history.
- `exclude` rules you configure are applied both to the soong scan and to the final closure/fallback classpath. Built-in defaults are only used by the scan. Before a user rule removes a jar from the closure, the plugin checks its class list: a jar whose classes have no other provider is kept with a warning in `:Aosp` / `L` (the same happens if the class list cannot be read).
- `:AospModules` or `source_roots` chooses the modules whose real sources you can jump into; everything else still resolves through jars.
- Java autobuild is derived automatically (off for whole-tree scope); `:Aosp` shows why.

## Commands

| Command | Description |
| --- | --- |
| `:Aosp` | Status panel (General / Java / Kotlin / C/C++). `e` fix Eclipse metadata, `m` modules, `r` rescan, `L` log, `<Tab>` details, `q` close |
| `:AospRescan[!]` | Rescan jars; `!` also restarts jdt.ls to re-apply start-time settings |
| `:AospModules` | Pick source modules: `<Space>` toggle, `/` filter, `Tab` expand, `r` auto, `<CR>` accept, `q` cancel |
| `:AospReset` | Remove everything the plugin wrote, including all cached checkouts |

## Window scope

With `scope = "auto"` the scope is derived once, on the first AOSP file of each checkout, and stays fixed for the session:

- cwd inside the tree → that directory (clamped to its enclosing git project root);
- cwd at the tree top → the whole checkout;
- cwd outside the tree → the git project root of the first AOSP file.

With `scope = "tree"` none of this applies: the whole checkout is the scope everywhere, whatever your cwd or current file. Your cwd is not changed and no restart is needed.

## Without build outputs (source-only)

Without `out/` the plugin does not fail, but navigation is degraded across all three languages:

- **Java**: no jar classpath is injected; only source roots are navigable. Whole-tree scope includes core framework sources by default; `:AospModules` / `source_roots` add more.
- **Kotlin**: the classpath channel gets an empty jar list, so Kotlin → Java dependency resolution is empty; source navigation still works.
- **C/C++**: both build-derived flag sources (`compdb`, `cc_deps`) live under `out/`, so clangd falls back to an approximate `Android.bp` parse — real compile flags arrive only after a build.

The statusline shows `AOSP:src`. After a full build of the tree, re-enter an AOSP buffer or run `:AospRescan` and the session switches to normal operation.

## C/C++ and Kotlin

- **C/C++**: clangd picks up compile flags from the build, falling back to `Android.bp`. The checkout's prebuilt clangd is preferred; a debounced restart keeps argv in sync.
- **Kotlin**: on by default. A small support file and a pinned language server keep it responsive on large trees; disable with `kotlin = { enabled = false }`.

### Compilation database (`SOONG_GEN_COMPDB=1`)

The `:Aosp` panel row `cpp origin` shows which tier supplies clangd's flags:

| origin | When | Notes |
| ------ | ---- | ----- |
| `compdb` | `out/soong/development/ide/compdb/compile_commands.json` exists | used directly; most precise per-file flags, including generated AIDL/proto header dirs |
| `cc_deps` | `out/soong/module_bp_cc_deps.json` exists (any ordinary build) | plugin extracts the owning module's flags into its own CDB under `stdpath("cache")`; **no `SOONG_GEN_COMPDB` needed** |
| `bp` | neither exists | heuristic fallback from the nearest `Android.bp` |

`cc_deps` only knows source-tree flags. Generated headers (AIDL/proto stubs, e.g. `android/net/InterfaceConfigurationParcel.h`) have no include dir there, so clangd can report `In included file: ... file not found` even when `gd` into a source-tree header works — the jump resolves one include, diagnostics parse the whole include graph. The generated header must also exist on disk: building the AIDL/proto target is required before any include path can help. The panel shows this limitation as `cpp generated headers`.

To generate the optional, most precise `compdb` tier:

1. Set up the build environment:

```sh
cd /path/to/android   # your AOSP checkout
source build/envsetup.sh
lunch <target>        # e.g. lunch aosp_arm64-eng
```

2. Enable compdb generation before building:

```sh
export SOONG_GEN_COMPDB=1
# optional: readable (pretty-printed) JSON
export SOONG_GEN_COMPDB_DEBUG=1
# optional: output directory; $(pwd) means the checkout root
export SOONG_LINK_COMPDB_TO=$(pwd)
```

3. Build, e.g. `mm` in a module directory, or `make -j8` for the whole tree.

The file usually lands at `out/soong/development/ide/compdb/compile_commands.json`. aosp-nav points clangd at that directory automatically when it appears (re-probed on every C/C++ file event), so no symlink is needed. A symlink at the checkout root is only for other tools that search upward for `compile_commands.json`:

```sh
ln -sf out/soong/development/ide/compdb/compile_commands.json .
```

Optional `~/.bashrc` helper that adds the vars to a normal build:

```sh
function make_ex() {
  SOONG_GEN_COMPDB=1 SOONG_GEN_COMPDB_DEBUG=1 make "$@"
  if [ -f out/soong/development/ide/compdb/compile_commands.json ]; then
    ln -sf out/soong/development/ide/compdb/compile_commands.json .
    echo "compile_commands.json is ready"
  fi
}
```

After `source ~/.bashrc`, use `make_ex -j8` when you want a compdb; `lunch` stays the same.

## Troubleshooting

Run `:Aosp` first — it shows what is active and what to fix.

- jdt.ls will not start ("requires at least Java ..."): the server itself needs JDK 25+ on current releases (older jdt.ls builds accept 17/21 — check your installed version), separate from the JDK that compiles AOSP sources. Verify with `java -version`, then set the launcher JDK as shown below. The plugin does not modify `cmd`.
- `gd` finds nothing: confirm the statusline shows `AOSP:*`; if the scope is too narrow, set `scope = "tree"`.
- No `out/`: source-only mode; build and rescan to restore jar-based navigation.
- The first index of a large tree is slow — expected, and one time only.
- Eclipse metadata warnings: press `e` in the panel only when it offers it.
- Cached state lives in `stdpath("cache")/aosp-nav` and is safe to delete; `:AospReset` clears all of it.

### Setting the launcher JDK

The jdtls Python wrapper picks the JDK that runs the server. `--java-executable` wins over `JAVA_HOME`, which wins over `PATH`. Put the flag in `cmd` — replace the path below with your own JDK. **Append** rather than overwrite, so LazyVim's own `cmd` entries (e.g. the lombok `--jvm-arg`) survive:

```lua
-- lua/plugins/jdtls.lua
return {
  {
    "mfussenegger/nvim-jdtls",
    ft = "java",
    opts = function(_, opts)
      opts.cmd = opts.cmd or { "jdtls" }
      table.insert(opts.cmd, "--java-executable=/path/to/jdk-25/bin/java")
    end,
  },
}
```

Without lazy.nvim, set the same flag on the config you pass to `start_or_attach`:

```lua
local config = {
  cmd = { "jdtls", "--java-executable=/path/to/jdk-25/bin/java" },
  root_dir = ...,            -- your usual root_dir
  -- ... other jdtls settings
}
require("jdtls").start_or_attach(config)
```

`cmd[1]` must be the `jdtls` wrapper on `PATH` (or its absolute path); `--jvm-arg=...` passes JVM options through the wrapper, while bare `-Xmx...` would land after `-jar` and be ignored.

## Development

```
lua tests/run.lua              # unit tests
lua tests/run_e2e.lua          # end-to-end tests
lua tests/run_spec_check.lua . # validate the README install spec
```

## License

MIT
