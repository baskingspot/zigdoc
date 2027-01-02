# zigdoc: view documentation for Zig standard library symbols. `just --list`
# shows the recipes. AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests. `zig build test` also checks formatting")]
[group("test")]
test:
    zig build test --summary all

[doc("Build the Nix package in the sandbox with no network, check that --version matches build.zig.zon, and run it. A stale package-set hash fails here")]
[group("test")]
package:
    #!/usr/bin/env bash
    set -euo pipefail
    nix build .#zigdoc --print-build-logs
    version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)".*/\1/p' build.zig.zon)
    test -n "${version}" || { echo "package: no .version line in build.zig.zon" >&2; exit 1; }
    expected="zigdoc ${version}"
    actual=$(./result/bin/zigdoc --version)
    if [ "${actual}" != "${expected}" ]; then
        echo "package: zigdoc --version printed '${actual}', expected '${expected}'" >&2
        exit 1
    fi
    PATH="$(dirname "$(command -v zig)"):$PATH" ./result/bin/zigdoc std.ArrayList > /dev/null

[doc("Print the Nix package-set hash after a dependency bump. Cold-fetches every dependency with `--fetch=all` and hashes the result; put the value in nix/package.nix")]
[group("build")]
nix-hash:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/src" "$tmp/global" "$tmp/local"
    cp build.zig build.zig.zon "$tmp/src/"
    cd "$tmp/src"
    ZIG_GLOBAL_CACHE_DIR="$tmp/global" ZIG_LOCAL_CACHE_DIR="$tmp/local" \
        zig build --fetch=all --pkg-dir "$tmp/p"
    mkdir -p "$tmp/p"
    nix hash path "$tmp/p"

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint, the shared house rules, ziglint fmt, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src build.zig build_reference.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github scripts
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src build.zig build_reference.zig
    nix fmt
    oxfmt README.md AGENTS.md .github scripts
    just --fmt

[doc("Build one release target into the prefix DIR, so the program lands in DIR/bin. A tag checkout passes GITHUB_REF_NAME as the version. The shared release workflow bundles it: the archive name and layout are the org's, not this repo's")]
[group("release")]
release-build TARGET DIR:
    #!/usr/bin/env bash
    set -euo pipefail
    args=(-Doptimize=ReleaseFast -Dstrip -Dtarget={{ TARGET }})
    if [ "${GITHUB_REF_TYPE:-}" = tag ]; then
        tag=${GITHUB_REF_NAME:?GITHUB_REF_NAME is required for a tag build}
        args+=(-Dversion="${tag#v}")
    fi
    zig build "${args[@]}" --prefix {{ DIR }}

[doc("Tag a release and push the tag, which starts the release workflow. Checks first: a clean tree on main, level with origin")]
[group("release")]
release VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    test -z "$(git status --porcelain)" || { echo "the tree is not clean" >&2; exit 1; }
    test "$(git branch --show-current)" = main || { echo "not on main" >&2; exit 1; }
    git fetch --quiet origin main
    test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" || { echo "main is not level with origin" >&2; exit 1; }
    git tag -s "v{{ VERSION }}" -m "v{{ VERSION }}"
    git push origin "v{{ VERSION }}"

[doc("Regenerate docs/content/reference.md, the command reference page, from `zigdoc --help`")]
[group("docs")]
reference:
    zig build reference

[doc("Build the site into zig-out/site/zigdoc/: the guide and the command reference. The router in baskingspot/site serves /zigdoc/... from it")]
[group("docs")]
doc: reference
    baskingspot-docs build zigdoc

[doc("Edit the guide with live reload (http://127.0.0.1:1111)")]
[group("docs")]
guide: reference
    baskingspot-docs serve zigdoc

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Everything CI runs: the tests, the Nix package, the lint, and the docs build")]
[group("ci")]
ci: test package lint doc
