use std/assert
use std/testing *
use support/isolation.nu
use support/qg.nu [write-project-compiler write-exit-tool]

const SCRIPT = path self | path dirname | path join ../devenv/files/quality-gate/quality-gate.nu
const FLAKE = path self | path dirname | path join ..
const QUALITY_GATE_FILES = path self | path dirname | path join ../devenv/files/quality-gate
const POLICY_SNAPSHOT = path self | path dirname | path join snapshots quality-gate-policy.json

def write-fixture-file [root: path, relative: string, content: string] {
    let target = $root | path join $relative
    let parent = $target | path dirname
    mkdir $parent
    $content | save --force $target
}

def quality-gate-environment [root: path]: nothing -> record {
    {
        QUALITY_GATE_PROJECT_DIR: $root
        QUALITY_GATE_GO_RULES: ($QUALITY_GATE_FILES | path join go rules)
        QUALITY_GATE_GO_CONFIG: ($QUALITY_GATE_FILES | path join go .golangci.yml)
        QUALITY_GATE_PYTHON_RULES: ($QUALITY_GATE_FILES | path join python rules)
        QUALITY_GATE_PYRIGHT_CONFIG: ($QUALITY_GATE_FILES | path join python pyrightconfig.json)
        QUALITY_GATE_RUFF_CONFIG: ($QUALITY_GATE_FILES | path join python ruff.toml)
        QUALITY_GATE_TYPESCRIPT_CONFIG: ($QUALITY_GATE_FILES | path join typescript tsconfig.quality-gate.json)
        QUALITY_GATE_TYPESCRIPT_RULES: ($QUALITY_GATE_FILES | path join typescript rules)
        QUALITY_GATE_OXLINT_CONFIG: ($QUALITY_GATE_FILES | path join typescript .oxlintrc.json)
        QUALITY_GATE_OXFMT_CONFIG: ($QUALITY_GATE_FILES | path join typescript .oxfmtrc.json)
        QUALITY_GATE_REPORT_POLICY: ($QUALITY_GATE_FILES | path join policy report-only.yaml)
        CI: ''
        QUALITY_GATE_CI: ''
        CI_PROJECT_PATH: ''
        QUALITY_GATE_REPORT_PROJECT: ''
        XDG_CACHE_HOME: ($root | path join .test-cache)
    }
}

def run-quality-gate [root: path, ...arguments: string] {
    with-env (quality-gate-environment $root) {
        ^nu $SCRIPT ...$arguments | complete
    }
}

def run-quality-gate-with-env [root: path, extra: record, ...arguments: string] {
    let environment = (quality-gate-environment $root) | merge $extra
    with-env $environment {
        ^nu $SCRIPT ...$arguments | complete
    }
}

def run-quality-gate-app [root: path, app: string, ...arguments: string] {
    with-env { QUALITY_GATE_PROJECT_DIR: $root } {
        cd $FLAKE
        ^nix --extra-experimental-features 'nix-command flakes' run $'($FLAKE)#($app)' -- ...$arguments | complete
    }
}

def write-executable [target: path, content: string] {
    let parent = $target | path dirname
    mkdir $parent
    let shell = $env.QUALITY_GATE_TEST_SH? | default ''
    let script = if ($shell | is-not-empty) and ($content | str starts-with '#!/bin/sh') {
        $content | str replace '#!/bin/sh' $'#!($shell)'
    } else {
        $content
    }
    $script | save --force $target
    ^chmod +x $target
}

def write-fake-tool [bin: path, name: string] {
    write-executable ($bin | path join $name) ([
        '#!/usr/bin/env nu'
        'def --wrapped main [...args: string] {'
        '    let log = if ("QUALITY_GATE_FAKE_LOG" in $env) { $env.QUALITY_GATE_FAKE_LOG } else { "" }'
        '    if ($log | is-not-empty) {'
        '        let previous = if ($log | path exists) { open --raw $log } else { "" }'
        '        ($previous + (($args | str join " ") + (char nl))) | save --force $log'
        '    }'
        '    let failure = if ("QUALITY_GATE_FAKE_FAILURE" in $env) { $env.QUALITY_GATE_FAKE_FAILURE } else { "false" }'
        '    if ($failure == "true") {'
        "        print 'diagnostic <bad> & \"quoted\"'"
        '        let exit_code = if ("QUALITY_GATE_FAKE_EXIT_CODE" in $env) { $env.QUALITY_GATE_FAKE_EXIT_CODE | into int } else { 1 }'
        '        exit $exit_code'
        '    }'
        '}'
    ] | str join (char nl))
}

def write-fake-node [bin: path, major: int] {
    write-executable ($bin | path join node) $'#!/bin/sh
printf "v($major).0.0\n"'
}

def write-fake-format-list-tool [bin: path, name: string] {
    write-executable ($bin | path join $name) '#!/bin/sh
printf "main.go\n"'
}

def write-ast-grep-config [root: path, language: string]: nothing -> path {
    let rules = $QUALITY_GATE_FILES | path join $language rules
    let config = $root | path join 'sgconfig.yaml'
    let content = if $language == 'typescript' {
        [
            'ruleDirs:'
            $'  - ($rules)'
            'languageGlobs:'
            '  typescript:'
            '    - "*.ts"'
            '    - "*.tsx"'
        ] | str join (char nl)
    } else {
        ['ruleDirs:' $'  - ($rules)'] | str join (char nl)
    }
    ($content + (char nl)) | save --force $config
    $config
}

def run-ast-grep [root: path, config: path] {
    with-env {} {
        cd $root
        ^ast-grep scan --config $config | complete
    }
}

def make-fixture []: nothing -> path {
    mktemp --directory | str trim
}

@test
def test-detects-all-languages [] {
    let root = make-fixture
    try {
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\n"
        write-fixture-file $root package.json '{"name":"fixture","scripts":{"test":"vitest run"}}'
        write-fixture-file $root tsconfig.json '{}'
        write-fixture-file $root dist/ignored/pyproject.toml "[project]\nname = 'ignored'\n"

        let result = run-quality-gate $root detect
        assert equal $result.exit_code 0
        assert ($result.stderr | str contains 'Detected project .: go, python, typescript')
        assert not ($result.stderr | str contains 'dist/ignored')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-fails-without-local-tests [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\n"

        let result = run-quality-gate $root test
        assert ($result.exit_code != 0)
        assert ($result.stdout | str contains 'No local tests were found')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-qg-script-requires-a-category-and-language [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\n"
        let result = with-env {
            QUALITY_GATE_PROJECT_DIR: $root
            QUALITY_GATE_SHORTCUT: true
        } {
            ^nu $SCRIPT qg | complete
        }
        assert ($result.exit_code != 0)
        assert ($result.stdout | str contains 'Usage: qg')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-detects-setup-py-and-ignores-nested-projects [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root setup.py "from setuptools import setup\nsetup(name='fixture')\n"
        write-fixture-file $root package.json '{"name":"not-typescript"}'
        write-fixture-file $root nested/package.json '{"name":"nested"}'
        write-fixture-file $root tools/api/pyproject.toml "[project]\nname = 'api'\nversion = '0.1.0'\n"
        write-fixture-file $root dist/ignored/pyproject.toml "[project]\nname = 'ignored'\n"
        write-fixture-file $root tests/ignored/pyproject.toml "[project]\nname = 'ignored'\n"
        write-fixture-file $root .gitignore "dist/\ntests/\n"

        let result = run-quality-gate $root detect
        assert equal $result.exit_code 0
        assert ($result.stderr | str contains 'Detected project .: python')
        assert ($result.stderr | str contains 'Detected project tools/api: python')
        assert not ($result.stderr | str contains 'dist/ignored')
        assert not ($result.stderr | str contains 'tests/ignored')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-changed-files-limit-detection-to-touched-projects [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root apps/api/go.mod "module example.com/api\n\ngo 1.23.0\n"
        write-fixture-file $root apps/web/pyproject.toml "[project]\nname = 'web'\nversion = '0.1.0'\n"
        let detection = $root | path join detection.env
        let result = run-quality-gate-with-env $root {
            QUALITY_GATE_CHANGED_FILES: "apps/api/main.go"
            QUALITY_GATE_DETECTION_FILE: $detection
        } detect
        assert equal $result.exit_code 0
        let values = open --raw $detection
        assert ($values | str contains 'QUALITY_GATE_PROJECT_COUNT=1')
        assert ($values | str contains 'QUALITY_GATE_LANGUAGES=go')
        assert not ($values | str contains 'python')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-hook-skips-when-no-project-is-affected [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root services/api/go.mod "module example.com/api\n\ngo 1.23.0\n"
        write-fixture-file $root tools/gen.py "value = 1\n"
        let result = run-quality-gate-with-env $root {
            QUALITY_GATE_CHANGED_FILES: "tools/gen.py"
        } hook python
        assert equal $result.exit_code 0
        assert ($result.stdout | str contains 'Summary: all 0 checks passed.')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-central-exclude-removes-a-project-from-the-gate [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root services/api/go.mod "module example.com/api\n\ngo 1.23.0\n"
        write-fixture-file $root legacy/old/pyproject.toml "[project]\nname = 'old'\nversion = '0.1.0'\n"
        write-fixture-file $root .quality-gate/exclude "legacy/\n"
        let result = run-quality-gate $root detect
        assert equal $result.exit_code 0
        assert ($result.stderr | str contains 'Detected project services/api: go')
        assert not ($result.stderr | str contains 'legacy/old')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-central-exclude-uses-git-glob-semantics [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        for path in ['gen/client' 'gen/other' 'apps/client'] {
            write-fixture-file $root ($'($path)/go.mod') "module example.com/fixture\n\ngo 1.23.0\n"
        }
        let cases = [
            {pattern: 'gen/client', expected: ['gen/other' 'apps/client']}
            {pattern: 'gen/client/', expected: ['gen/other' 'apps/client']}
            {pattern: '**/client', expected: ['gen/other']}
            {pattern: 'gen/*', expected: ['apps/client']}
        ]
        for case in $cases {
            write-fixture-file $root .quality-gate/exclude $case.pattern
            let result = run-quality-gate $root detect
            assert equal $result.exit_code 0
            for directory in $case.expected {
                assert ($result.stderr | str contains $'Detected project ($directory): go')
            }
            assert not ($result.stderr | str contains 'Detected project gen/client: go')
        }
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-central-exclude-is-only-allowed-at-repository-root [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root services/api/go.mod "module example.com/api\n\ngo 1.23.0\n"
        write-fixture-file $root services/api/.quality-gate/exclude "generated/\n"
        let result = run-quality-gate $root detect
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'allowed only at the repository root')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-fix-continues-after-a-nonfixable-ruff-failure [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fixture-file $root services/one/pyproject.toml "[project]\nname = 'one'\nversion = '0.1.0'\n"
        write-fixture-file $root services/one/app.py "value = 1\n"
        write-fixture-file $root services/two/pyproject.toml "[project]\nname = 'two'\nversion = '0.1.0'\n"
        write-fixture-file $root services/two/app.py "value = 2\n"
        write-fake-tool $bin ruff
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
            QUALITY_GATE_FAKE_FAILURE: "true"
        } fix python
        assert equal $result.exit_code 0
        assert equal (open --raw $log | lines | length) 4
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-typescript-typecheck-requires-a-lockfile [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        write-fixture-file $root package.json "{\n  \"name\": \"fixture\",\n  \"private\": true\n}\n"
        write-fixture-file $root tsconfig.json "{\n  \"compilerOptions\": {\n    \"strict\": true\n  }\n}\n"
        write-fixture-file $root .node-version "26\n"
        write-fake-node $bin 26
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
        } typecheck typescript
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'No lockfile found')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-python-typecheck-requires-uv-lockfile [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\n"
        write-fixture-file $root app.py "value: int = 1\n"
        let result = run-quality-gate $root typecheck python
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'require uv.lock')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-pnpm-typecheck-requires-a-versioned-package-manager [] {
    let root = make-fixture
    try {
        write-fixture-file $root package.json '{"name":"fixture","private":true}'
        write-fixture-file $root pnpm-lock.yaml "lockfileVersion: 9.0\n"
        write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
        write-fixture-file $root .node-version "26\n"
        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fake-node $bin 26
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
        } typecheck typescript
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'requires package.json packageManager')

        write-fixture-file $root package.json "{\n  \"name\": \"fixture\",\n  \"private\": true,\n  \"packageManager\": \"pnpm@9.1.0\"\n}\n"
        write-fake-tool $bin pnpm
        write-project-compiler $root tsc 'echo "$@" >> "$QUALITY_GATE_FAKE_LOG"' --files []
        let valid = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
        } typecheck typescript
        assert equal $valid.exit_code 0
        let calls = open --raw $log | lines
        assert ($calls | any {|line| $line | str contains 'install --frozen-lockfile' })
        assert ($calls | any {|line| $line | str starts-with '--noEmit --project' })
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-bun-typecheck-requires-a-versioned-package-manager-and-a-frozen-lockfile [] {
    let root = make-fixture
    try {
        write-fixture-file $root package.json '{"name":"fixture","private":true}'
        write-fixture-file $root bun.lock "{\n  \"lockfileVersion\": 2,\n  \"workspaces\": {\n    \"\": {\n      \"name\": \"fixture\",\n    },\n  },\n  \"packages\": {},\n}\n"
        write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
        write-fixture-file $root .node-version "26\n"
        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fake-node $bin 26
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
        } typecheck typescript
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'bun.lock requires package.json packageManager: bun@<version>')

        write-fixture-file $root package.json "{\n  \"name\": \"fixture\",\n  \"private\": true,\n  \"packageManager\": \"bun@1.4.4\"\n}\n"
        write-fake-tool $bin bun
        write-project-compiler $root tsc 'echo "$@" >> "$QUALITY_GATE_FAKE_LOG"' --files []
        let valid = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
        } typecheck typescript
        assert equal $valid.exit_code 0 $'($valid.stdout)($valid.stderr)'
        let calls = open --raw $log | lines
        assert equal ($calls | first) 'install --frozen-lockfile'
        assert ($calls | any {|line| $line | str starts-with '--noEmit --project' })
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

# `bun test` is Bun's own test runner, not the project's `scripts.test`, so a
# Bun project runs `bun run test`, as npm and pnpm run `run test`.
@test
def test-typescript-tests-run-the-test-script-with-the-manager-of-the-lockfile [] {
    let cases = [
        {lockfile: package-lock.json, manager: npm, declaration: null, install: 'ci', fix: 'npm test'}
        {lockfile: pnpm-lock.yaml, manager: pnpm, declaration: 'pnpm@10.0.0', install: 'install --frozen-lockfile', fix: 'pnpm test'}
        {lockfile: bun.lock, manager: bun, declaration: 'bun@1.4.4', install: 'install --frozen-lockfile', fix: 'bun run test'}
    ]
    for case in $cases {
        let root = make-fixture
        try {
            let bin = $root | path join bin
            let log = $root | path join commands.log
            let package = {name: 'fixture', private: true, scripts: {test: 'unit'}}
            let package = if $case.declaration == null { $package } else { $package | insert packageManager $case.declaration }
            write-fixture-file $root package.json ($package | to json)
            write-fixture-file $root $case.lockfile "{}\n"
            write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
            write-fixture-file $root .node-version "26\n"
            write-fixture-file $root src/app.test.ts "export {};\n"
            write-fake-node $bin 26
            write-executable ($bin | path join $case.manager) ([
                '#!/bin/sh'
                'echo "$@" >> "$QUALITY_GATE_FAKE_LOG"'
                'if [ "$1" = run ] && [ -n "$QUALITY_GATE_FAKE_TEST_FAILURE" ]; then exit 1; fi'
            ] | str join (char nl))
            let environment = {PATH: ($env.PATH | prepend $bin), QUALITY_GATE_FAKE_LOG: $log}
            let passed = run-quality-gate-with-env $root $environment test
            assert equal $passed.exit_code 0 $'($case.manager): ($passed.stdout)($passed.stderr)'
            assert equal (open --raw $log | lines) [$case.install 'run test'] $case.manager
            let failed = run-quality-gate-with-env $root ($environment | insert QUALITY_GATE_FAKE_TEST_FAILURE '1') test
            assert ($failed.exit_code != 0) $case.manager
            assert ($failed.stdout | str contains 'Category: `finding`') $'($case.manager): ($failed.stdout)'
            assert ($failed.stdout | str contains $'How to fix: ($case.fix)') $'($case.manager): ($failed.stdout)'
        } catch {|error|
            rm --recursive --force $root
            error make {msg: $error.msg}
        }
        rm --recursive --force $root
    }
}

@test
def test-nuxt-is-prepared-with-the-manager-of-the-lockfile-without-installing-it [] {
    let cases = [
        {lockfile: package-lock.json, manager: npm, declaration: null, calls: ['ci' 'exec --no -- nuxt prepare']}
        {lockfile: pnpm-lock.yaml, manager: pnpm, declaration: 'pnpm@10.0.0', calls: ['install --frozen-lockfile' 'exec nuxt prepare']}
        {lockfile: bun.lock, manager: bun, declaration: 'bun@1.4.4', calls: ['install --frozen-lockfile' 'x --no-install nuxt prepare']}
    ]
    for case in $cases {
        let root = make-fixture
        try {
            let bin = $root | path join bin
            let log = $root | path join commands.log
            let package = {name: 'fixture', private: true}
            let package = if $case.declaration == null { $package } else { $package | insert packageManager $case.declaration }
            write-fixture-file $root package.json ($package | to json)
            write-fixture-file $root $case.lockfile "{}\n"
            write-fixture-file $root nuxt.config.ts "export default {};\n"
            write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
            write-fixture-file $root .node-version "26\n"
            write-fake-node $bin 26
            write-fake-tool $bin $case.manager
            write-project-compiler $root vue-tsc 'exit 0' --files []
            let result = run-quality-gate-with-env $root {
                PATH: ($env.PATH | prepend $bin)
                QUALITY_GATE_FAKE_LOG: $log
            } typecheck typescript
            assert equal $result.exit_code 0 $'($case.manager): ($result.stdout)($result.stderr)'
            assert equal (open --raw $log | lines) $case.calls $case.manager
        } catch {|error|
            rm --recursive --force $root
            error make {msg: $error.msg}
        }
        rm --recursive --force $root
    }
}

@test
def test-a-stray-bun-lockfile-does-not-change-the-manager-of-an-npm-or-pnpm-project [] {
    let cases = [
        {lockfile: package-lock.json, manager: npm, declaration: null, install: 'ci'}
        {lockfile: pnpm-lock.yaml, manager: pnpm, declaration: 'pnpm@10.0.0', install: 'install --frozen-lockfile'}
    ]
    for case in $cases {
        let root = make-fixture
        try {
            let bin = $root | path join bin
            let log = $root | path join commands.log
            let package = {name: 'fixture', private: true}
            let package = if $case.declaration == null { $package } else { $package | insert packageManager $case.declaration }
            write-fixture-file $root package.json ($package | to json)
            write-fixture-file $root $case.lockfile "{}\n"
            write-fixture-file $root bun.lock "{}\n"
            write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
            write-fixture-file $root .node-version "26\n"
            write-fake-node $bin 26
            write-fake-tool $bin $case.manager
            write-exit-tool $bin bun 1 'bun must not run'
            write-project-compiler $root tsc 'exit 0' --files []
            let result = run-quality-gate-with-env $root {
                PATH: ($env.PATH | prepend $bin)
                QUALITY_GATE_FAKE_LOG: $log
            } typecheck typescript
            assert equal $result.exit_code 0 $'($case.manager): ($result.stdout)($result.stderr)'
            assert equal (open --raw $log | lines) [$case.install] $case.manager
        } catch {|error|
            rm --recursive --force $root
            error make {msg: $error.msg}
        }
        rm --recursive --force $root
    }
}

@test
def test-format-category-writes-summary-and-junit [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let log = $root | path join commands.log
        let summary = $root | path join summary.md
        let junit = $root | path join junit.xml
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root main.go "package main\n\nfunc main() {}\n"
        write-fake-tool $bin gofumpt
        write-fake-tool $bin goimports
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
            QUALITY_GATE_SUMMARY_FILE: $summary
            QUALITY_GATE_JUNIT_FILE: $junit
            QUALITY_GATE_REVISION: "fixture-revision"
        } category format
        assert equal $result.exit_code 0
        let summary_content = open --raw $summary
        let junit_content = open --raw $junit
        assert ($summary_content | str contains 'Revision: `fixture-revision`')
        assert ($summary_content | str contains '`format:go:gofumpt`')
        assert ($junit_content | str contains 'tests="2" failures="0"')
        assert (($log | path exists))
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-format-findings-are-categorized-as-findings [] {
    let fixtures = [
        { language: python, tool: ruff, extension: py, manifest: "pyproject.toml", source: "app.py" }
        { language: go, tool: gofumpt, extension: go, manifest: "go.mod", source: "main.go" }
        { language: typescript, tool: oxfmt, extension: ts, manifest: "package.json", source: "src/app.ts" }
    ]
    for fixture in $fixtures {
        let root = make-fixture
        try {
            let bin = $root | path join bin
            let manifest = if $fixture.language == python {
                "[project]\nname = 'fixture'\nversion = '0.1.0'\n"
            } else if $fixture.language == go {
                "module example.com/fixture\n\ngo 1.23.0\n"
            } else {
                '{"name":"fixture","private":true}'
            }
            write-fixture-file $root $fixture.manifest $manifest
            if $fixture.language == typescript {
                write-fixture-file $root tsconfig.json '{}'
            }
            write-fixture-file $root $fixture.source "value = 1\n"
            if $fixture.language == go {
                write-fake-format-list-tool $bin gofumpt
                write-fake-format-list-tool $bin goimports
            } else {
                write-fake-tool $bin $fixture.tool
            }
            let result = if $fixture.language == go {
                run-quality-gate-with-env $root {
                    PATH: ($env.PATH | prepend $bin)
                } category format
            } else {
                run-quality-gate-with-env $root {
                    PATH: ($env.PATH | prepend $bin)
                    QUALITY_GATE_FAKE_FAILURE: "true"
                } category format
            }
            assert ($result.exit_code != 0)
            let output = $result.stdout + $result.stderr
            assert ($output | str contains 'Category: `finding`')
        } catch {|error|
            rm --recursive --force $root
            error make {msg: $'($fixture.language): ($error | to text)'}
        }
        rm --recursive --force $root
    }
}

@test
def test-failing-check-escapes-junit-diagnostics [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let junit = $root | path join junit.xml
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fake-tool $bin golangci-lint
        write-fake-tool $bin go
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_FAILURE: "true"
            QUALITY_GATE_JUNIT_FILE: $junit
        } category lint
        assert ($result.exit_code != 0)
        # `from xml` rejects a report that is not well-formed, so this also proves
        # that the diagnostics (`<bad> & "quoted"`) did not break the document.
        let document = open --raw $junit | from xml
        let failures = $document.content
            | where tag == testsuite
            | each {|suite| $suite.content | where tag == testcase }
            | flatten
            | each {|case| $case.content | where tag == failure }
            | flatten
        assert equal ($failures | length) 2
        for failure in $failures {
            let message = $failure.attributes.message
            assert ($message | str starts-with 'Category: finding') $message
            assert ($message | str contains 'diagnostic <bad> & "quoted"') $'the attribute must round-trip through XML escaping: ($message)'
            # The CDATA copy is raw text. Escaping it as well would show up as
            # `&lt;` once the report is parsed.
            let text = $failure.content | get content | str join ''
            assert ($text | str contains 'diagnostic <bad> & "quoted"') $'the CDATA must hold the raw diagnostics: ($text)'
            assert not ($text | str contains '&lt;') $'the CDATA is escaped twice: ($text)'
        }
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-report-mode-reports-failures-without-blocking [] {
        let root = make-fixture
    try {
        let bin = $root | path join bin
        let summary = $root | path join summary.md
        let report_until = ((date now) + 30day | format date '%Y-%m-%d')
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root .quality-gate/exclude "generated/\n"
        write-fake-tool $bin golangci-lint
        write-fake-tool $bin go
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_FAILURE: "true"
            QUALITY_GATE_MODE: "report"
            QUALITY_GATE_REPORT_UNTIL: $report_until
            QUALITY_GATE_SUMMARY_FILE: $summary
        } category lint
        assert equal $result.exit_code 0
        assert ((open --raw $summary) | str contains 'Mode: `report-only`')
        assert ((open --raw $summary) | str contains 'Exclusions: generated/')
        assert ((open --raw $summary) | str contains 'REPORT-ONLY')
        assert ((open --raw $summary) | str contains 'Category: `finding`')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-engine-failures_are_distinguished_from_findings [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let summary = $root | path join summary.md
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fake-tool $bin golangci-lint
        write-fake-tool $bin go
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_FAILURE: "true"
            QUALITY_GATE_FAKE_EXIT_CODE: "3"
            QUALITY_GATE_SUMMARY_FILE: $summary
        } category lint
        assert ($result.exit_code != 0)
        assert ((open --raw $summary) | str contains 'Category: `engine`')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-report-mode-requires-a-valid-deadline [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fake-tool $bin golangci-lint
        write-fake-tool $bin go
        let in_days = {|days| (date now) + ($days * 1day) | format date '%Y-%m-%d' }
        let cases = [
            {name: missing, extra: {}, expected: 'requires QUALITY_GATE_REPORT_UNTIL'}
            {name: malformed, extra: {QUALITY_GATE_REPORT_UNTIL: 'not-a-date'}, expected: 'Invalid QUALITY_GATE_REPORT_UNTIL'}
            {name: expired, extra: {QUALITY_GATE_REPORT_UNTIL: (do $in_days (-2))}, expected: 'expired'}
            {name: 'one day past the window', extra: {QUALITY_GATE_REPORT_UNTIL: (do $in_days 46)}, expected: 'cannot be more than 45 days'}
            {name: 'far future', extra: {QUALITY_GATE_REPORT_UNTIL: '2099-01-01'}, expected: 'cannot be more than 45 days'}
        ]
        for case in $cases {
            let environment = {
                PATH: ($env.PATH | prepend $bin)
                QUALITY_GATE_FAKE_FAILURE: "false"
                QUALITY_GATE_MODE: "report"
            } | merge $case.extra
            let result = run-quality-gate-with-env $root $environment category lint
            assert ($result.exit_code != 0) $'($case.name): must be refused'
            assert (($result.stdout + $result.stderr) | str contains $case.expected) $'($case.name): expected "($case.expected)", got: ($result.stderr)'
        }
        # The last day inside the window is accepted: the cap is 45 days, not less.
        let inside = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_FAILURE: "true"
            QUALITY_GATE_MODE: "report"
            QUALITY_GATE_REPORT_UNTIL: (do $in_days 44)
        } category lint
        assert equal $inside.exit_code 0 $'44 days ahead must be accepted: ($inside.stderr)'
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-report-mode-requires-central-ci-allowlist [] {
    let root = make-fixture
    try {
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        let report_until = ((date now) + 30day | format date '%Y-%m-%d')
        let result = run-quality-gate-with-env $root {
            QUALITY_GATE_CI: "true"
            QUALITY_GATE_REPORT_PROJECT: "iplanrio/not-approved"
            QUALITY_GATE_MODE: "report"
            QUALITY_GATE_REPORT_UNTIL: $report_until
        } category lint
        assert ($result.exit_code != 0)
        assert (($result.stdout + $result.stderr) | str contains 'not approved for report-only')

        let without_project = run-quality-gate-with-env $root {
            CI: "true"
            QUALITY_GATE_MODE: "report"
            QUALITY_GATE_REPORT_UNTIL: $report_until
        } category lint
        assert ($without_project.exit_code != 0)
        assert (($without_project.stdout + $without_project.stderr) | str contains 'identify the project')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-detection-warns-about-unsupported-python-managers [] {
    let root = make-fixture
    try {
        write-fixture-file $root setup.py "from setuptools import setup\nsetup(name='legacy')\n"
        let setup_result = run-quality-gate $root detect
        assert equal $setup_result.exit_code 0
        assert ($setup_result.stderr | str contains 'setup.py without pyproject.toml')

        rm --force ($root | path join setup.py)
        write-fixture-file $root pyproject.toml "[tool.poetry]\nname = 'legacy'\nversion = '0.1.0'\n"
        let poetry_result = run-quality-gate $root detect
        assert equal $poetry_result.exit_code 0
        assert ($poetry_result.stderr | str contains 'declares Poetry')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-typecheck-failure-suggests-go-build [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let summary = $root | path join summary.md
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fake-tool $bin go
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_FAILURE: "true"
            QUALITY_GATE_SUMMARY_FILE: $summary
        } category typecheck
        assert ($result.exit_code != 0)
        assert ((open --raw $summary) | str contains 'How to fix it:')
        assert ((open --raw $summary) | str contains 'go build ./...')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-local-go-config-is-warned-and-central-config-is-used [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root .golangci.yml "linters:\n  disable-all: true\n"
        write-fake-tool $bin golangci-lint
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
        } lint go golangci
        assert equal $result.exit_code 0
        assert ($result.stderr | str contains 'Ignoring local quality configuration')
        assert ((open --raw $log) | str contains '--config')
        assert not ((open --raw $log) | str contains ($root | path join .golangci.yml))
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-local-ast-grep-rules-are-run-after-central-rules [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root sgconfig.yaml "ruleDirs:\n  - rules\n"
        write-fixture-file $root .quality-gate/sgconfig.yaml "ruleDirs:\n  - rules\n"
        write-fake-tool $bin ast-grep
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
        } lint go strlint
        assert equal $result.exit_code 0
        let commands = open --raw $log | lines
        assert equal ($commands | length) 2
        assert (($commands | get 1) | str contains 'scan --config .quality-gate/sgconfig.yaml')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-central-ast-grep-rules-reject-invalid-code [] {
    let cases = [
        {
            language: go
            file: main.go
            valid: "package main\n\nimport \"fmt\"\n\nfunc main() { _ = fmt.Errorf(\"failed: %w\", err) }\n"
            invalid: "package main\n\nimport (\n  \"fmt\"\n  \"net/http\"\n)\n\nfunc main() {\n  panic(\"bad\")\n  _, _ = http.Get(\"https://example.com\")\n  _ = fmt.Errorf(\"failed: %v\", err)\n}\n"
            rules: [no-panic no-http-default-client]
        }
        {
            language: python
            file: app.py
            valid: "import ast\nimport logging\n\nlogger = logging.getLogger(__name__)\nvalue = ast.literal_eval(source)\nlogger.info(\"value=%s\", value)\n"
            invalid: "def parse(source):\n    print(eval(source))\n    try:\n        return source\n    except:\n        return None\n"
            rules: [no-eval]
        }
        {
            language: typescript
            file: app.ts
            valid: "const value = input as string;\nconst other = input as unknown;\n"
            invalid: "const value = input as any;\nconsole.log(value);\n"
            rules: [no-any-assertion no-console]
        }
    ]

    for case in $cases {
        let root = make-fixture
        try {
            write-fixture-file $root $case.file $case.valid
            let config = write-ast-grep-config $root $case.language
            let valid = run-ast-grep $root $config
            assert equal $valid.exit_code 0

            write-fixture-file $root $case.file $case.invalid
            let invalid = run-ast-grep $root $config
            assert ($invalid.exit_code != 0)
            for rule in $case.rules {
                assert (($invalid.stdout + $invalid.stderr) | str contains $'error[($rule)]')
            }
        } catch {|error|
            rm --recursive --force $root
            error make {msg: $error.msg}
        }
        rm --recursive --force $root
    }
}

@test
def test-curated-policy-snapshot-is-current [] {
    let snapshot = open $POLICY_SNAPSHOT
    let ruff = open ($QUALITY_GATE_FILES | path join python ruff.toml)
    let pyright = open ($QUALITY_GATE_FILES | path join python pyrightconfig.json)
    let golangci = open ($QUALITY_GATE_FILES | path join go .golangci.yml)
    let oxlint = open ($QUALITY_GATE_FILES | path join typescript .oxlintrc.json)
    let typescript = open ($QUALITY_GATE_FILES | path join typescript tsconfig.quality-gate.json)
    let rule_files = {|language|
        glob ($QUALITY_GATE_FILES | path join $language rules '*.yaml')
        | sort
        | each {|file| { name: ($file | path basename), sha256: (open --raw $file | hash sha256 | str trim) } }
        | reduce --fold {} {|rule, table| $table | insert $rule.name $rule.sha256 }
    }
    let actual = {
        python: {
            ruff_select: $ruff.lint.select
            ruff_ignore: ($ruff.lint.ignore? | default [])
            ruff_per_file_ignores: ($ruff.lint."per-file-ignores"? | default {})
            basedpyright: $pyright
            ast_grep_rules: (do $rule_files python)
        }
        go: {
            default: $golangci.linters.default
            linters_enable: $golangci.linters.enable
            run: $golangci.run
            exclusions: $golangci.linters.exclusions
            nolintlint: $golangci.linters.settings.nolintlint
            errcheck: $golangci.linters.settings.errcheck
            gocritic_settings_sha256: ($golangci.linters.settings.gocritic | to json | hash sha256 | str trim)
            staticcheck_settings_sha256: ($golangci.linters.settings.staticcheck | to json | hash sha256 | str trim)
            ast_grep_rules: (do $rule_files go)
        }
        typescript: {
            compiler_options: $typescript.compilerOptions
            oxlint_plugins: $oxlint.plugins
            oxlint_overrides: $oxlint.overrides
            rules: $oxlint.rules
            ast_grep_rules: (do $rule_files typescript)
        }
    }
    # Regenerate with QUALITY_GATE_UPDATE_SNAPSHOT=1 and review the diff.
    if ($env.QUALITY_GATE_UPDATE_SNAPSHOT? | default '') == '1' {
        $actual | to json --indent 2 | $in + (char nl) | save --force $POLICY_SNAPSHOT
        return
    }
    assert equal $actual $snapshot
}

@test
def test-quality-gate-app-runs-the-embedded-script [] {
    let root = make-fixture
    try {
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        let result = with-env { QUALITY_GATE_PROJECT_DIR: $root } {
            cd $FLAKE
            ^nix --extra-experimental-features 'nix-command flakes' run $'($FLAKE)#quality-gate' -- detect | complete
        }
        assert equal $result.exit_code 0
        assert ($result.stderr | str contains 'Detected project .: go')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-go-app-runs-real-static-checks [] {
    let root = make-fixture
    try {
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        write-fixture-file $root main.go "package main\n\nfunc main() {}\n"
        let passing = run-quality-gate-app $root quality-gate-go ci
        assert equal $passing.exit_code 0
        assert (($passing.stdout) =~ 'Summary: all [1-9][0-9]* checks passed') 'at least one check must have run'
        let files = glob ($root | path join '*') | each {|file| $file | path basename }
        assert ($files | all {|file| $file in ['go.mod' 'main.go'] })

        write-fixture-file $root main.go "package main\n\nfunc main() { panic(\"forbidden\") }\n"
        let failing = run-quality-gate-app $root quality-gate-go ci
        assert ($failing.exit_code != 0)
        assert (($failing.stdout + $failing.stderr) | str contains 'no-panic')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-python-app-runs-real-lint-checks [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\nrequires-python = '>=3.13'\ndependencies = []\n"
        write-fixture-file $root app.py "def add(left: int, right: int) -> int:\n    return left + right\n"
        let lock = with-env {} {
            cd $root
            ^uv lock | complete
        }
        assert equal $lock.exit_code 0
        let result = run-quality-gate-app $root quality-gate-python category lint
        assert equal $result.exit_code 0
        assert (($result.stdout) =~ 'Summary: all [1-9][0-9]* checks passed') 'at least one check must have run'

        let bin = $root | path join bin
        let log = $root | path join commands.log
        write-fake-tool $bin basedpyright
        let basedpyright = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_FAKE_LOG: $log
        } typecheck python basedpyright
        assert equal $basedpyright.exit_code 0
        let command = open --raw $log
        assert ($command | str contains '--project')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-python-app-runs-real-format-check [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\nrequires-python = '>=3.13'\ndependencies = []\n"
        write-fixture-file $root app.py "def add(left: int, right: int) -> int:\n    return left + right\n"
        let lock = with-env {} {
            cd $root
            ^uv lock | complete
        }
        assert equal $lock.exit_code 0
        let result = run-quality-gate-app $root quality-gate-python category format
        assert equal $result.exit_code 0
        assert ($result.stdout | str contains 'format:python:ruff')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-python-typecheck-resolves-venv-dependencies [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture-app'\nversion = '0.1.0'\nrequires-python = '>=3.13'\ndependencies = ['fixture-lib']\n\n[tool.uv.sources]\nfixture-lib = { path = 'fixture-lib' }\n"
        write-fixture-file $root fixture-lib/pyproject.toml "[project]\nname = 'fixture-lib'\nversion = '0.1.0'\nrequires-python = '>=3.13'\n\n[build-system]\nrequires = ['hatchling']\nbuild-backend = 'hatchling.build'\n"
        write-fixture-file $root fixture-lib/src/fixture_lib/__init__.py "VALUE: str = 'from the fixture dependency'\n"
        write-fixture-file $root fixture-lib/src/fixture_lib/py.typed ''
        write-fixture-file $root app.py "from fixture_lib import VALUE\n\nresult: str = VALUE\n"
        write-fixture-file $root .gitignore "fixture-lib/\n"
        ^git -C $root init --quiet
        ^git -C $root add pyproject.toml app.py .gitignore

        let lock = with-env {} {
            cd $root
            ^uv lock | complete
        }
        assert equal $lock.exit_code 0

        let result = run-quality-gate-app $root quality-gate-python category typecheck
        assert equal $result.exit_code 0
        assert (($result.stdout) =~ 'Summary: all [1-9][0-9]* checks passed') 'at least one check must have run'
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-python-typecheck-resolves-first-party-imports [] {
    let root = make-fixture
    try {
        write-fixture-file $root pyproject.toml "[project]\nname = 'fixture-app'\nversion = '0.1.0'\nrequires-python = '>=3.13'\n\n[tool.uv]\npackage = false\n"
        write-fixture-file $root app/__init__.py ''
        write-fixture-file $root app/models.py "class User:\n    name: str = ''\n"
        write-fixture-file $root app/api/__init__.py ''
        write-fixture-file $root app/api/routes.py "from app.models import User\n\n\ndef get_user() -> User:\n    return User()\n"
        ^git -C $root init --quiet
        let lock = with-env {} {
            cd $root
            ^uv lock | complete
        }
        assert equal $lock.exit_code 0
        let result = run-quality-gate-app $root quality-gate-python category typecheck
        assert equal $result.exit_code 0
        assert (($result.stdout) =~ 'Summary: all [1-9][0-9]* checks passed') 'at least one check must have run'
        assert not (($root | path join .quality-gate-pyrightconfig.json) | path exists)
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-typescript-app-runs-real-format-and-lint-checks [] {
    let root = make-fixture
    try {
        write-fixture-file $root package.json "{\n  \"name\": \"fixture\",\n  \"private\": true\n}\n"
        write-fixture-file $root tsconfig.json "{\n  \"compilerOptions\": {\n    \"strict\": true\n  }\n}\n"
        write-fixture-file $root src/app.ts "export const add = (left: number, right: number): number => left + right;\n"
        let formatting = run-quality-gate-app $root quality-gate-typescript category format
        assert equal $formatting.exit_code 0
        let linting = run-quality-gate-app $root quality-gate-typescript category lint
        assert equal $linting.exit_code 0
        assert (($linting.stdout) =~ 'Summary: all [1-9][0-9]* checks passed') 'at least one check must have run'
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-react-project-uses-oxlint-react-and-a11y-rules [] {
    let root = make-fixture
    try {
        write-fixture-file $root package.json '{"name":"fixture","private":true,"dependencies":{"react":"19.0.0"}}'
        write-fixture-file $root tsconfig.json '{"compilerOptions":{"strict":true}}'
        write-fixture-file $root src/app.tsx "import { useState } from 'react';\n\nexport function Bad({ condition }: { condition: boolean }) {\n    if (condition) {\n        const [value] = useState(0);\n        return <div>{value}</div>;\n    }\n    return <img src='avatar.png' />;\n}\n"
        let result = run-quality-gate-app $root quality-gate-typescript category lint
        assert ($result.exit_code != 0)
        let output = $result.stdout + $result.stderr
        assert ($output | str contains 'react-hooks(rules-of-hooks)')
        assert ($output | str contains 'jsx-a11y(alt-text)')
        assert not ($output | str contains 'react-doctor')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-typescript-solution-references-preserve-project-options [] {
    let root = make-fixture
    try {
        let bin = $root | path join bin
        write-fixture-file $root package.json "{\n  \"name\": \"fixture\",\n  \"private\": true\n}\n"
        write-fixture-file $root package-lock.json "{\n  \"name\": \"fixture\",\n  \"version\": \"1.0.0\",\n  \"lockfileVersion\": 3,\n  \"requires\": true,\n  \"packages\": {\n    \"\": {\n      \"name\": \"fixture\",\n      \"version\": \"1.0.0\"\n    }\n  }\n}\n"
        write-fixture-file $root .node-version "26\n"
        write-fixture-file $root tsconfig.json "{\n  \"files\": [],\n  \"references\": [{\"path\": \"./tsconfig.app.json\"}]\n}\n"
        write-fixture-file $root tsconfig.app.json "{\n  \"compilerOptions\": {\n    \"jsx\": \"react-jsx\",\n    \"target\": \"ES2022\",\n    \"module\": \"ESNext\"\n  },\n  \"include\": [\"src\"]\n}\n"
        write-fixture-file $root src/main.tsx "export const value = <div />;\n"
        write-executable ($bin | path join tsc-show-config) ([
            '#!/usr/bin/env nu'
            'def --wrapped main [...args: string] {'
            '    let index = ($args | enumerate | where item == "--project" | get index | first)'
            '    let project = $args | get ($index + 1)'
            '    let source = (open $project | get --optional extends | default $project)'
            '    if ($source | str ends-with "tsconfig.app.json") {'
            "        print '{\"compilerOptions\":{\"jsx\":\"react-jsx\",\"target\":\"es2022\",\"module\":\"esnext\"},\"files\":[\"./src/main.tsx\"]}'"
            '    } else {'
            "        print '{\"compilerOptions\":{},\"references\":[{\"path\":\"./tsconfig.app.json\"}]}'"
            '    }'
            '}'
        ] | str join (char nl))
        write-fake-node $bin 26
        write-fake-tool $bin npm
        let captured = $root | path join captured-configs
        mkdir $captured
        write-executable ($root | path join node_modules .bin tsc) ([
            '#!/bin/sh'
            $'if [ "$1" = "--showConfig" ]; then exec "($bin | path join tsc-show-config)" "$@"; fi'
            'while [ "$#" -gt 0 ]; do'
            '  if [ "$1" = "--project" ]; then project="$2"; fi'
            '  shift'
            'done'
            $'cp "$project" "($captured)/${project##*/}"'
            $'echo "${project%/*}" >> "($captured)/directories.log"'
        ] | str join (char nl))
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
        } typecheck typescript
        assert equal $result.exit_code 0
        let configs = glob ($captured | path join '.quality-gate-tsconfig.*.json')
        assert equal ($configs | length) 1
        let config = open ($configs | first)
        assert equal $config.compilerOptions.jsx 'react-jsx'
        assert equal $config.compilerOptions.strict true
        assert ($config.files | any {|file| $file | str ends-with 'src/main.tsx' })
        assert equal (open --raw ($captured | path join directories.log) | str trim) ($root | path expand | into string)
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-detect-appends-to-the-file-the-adapter-already-wrote [] {
    let root = make-fixture
    try {
        ^git -C $root init --quiet
        write-fixture-file $root go.mod "module example.com/fixture\n\ngo 1.23.0\n"
        let detection = $root | path join detection.env
        let pinned = 'QUALITY_GATE_PIPELINE_REVISION=0123456789abcdef0123456789abcdef01234567'
        $'($pinned)(char nl)' | save $detection
        let result = run-quality-gate-with-env $root {QUALITY_GATE_DETECTION_FILE: $detection} detect
        assert equal $result.exit_code 0 $result.stderr
        let lines = open --raw $detection | lines
        assert ($pinned in $lines) $'the revision pinned for the pipeline was overwritten: ($lines | to nuon)'
        assert ('QUALITY_GATE_HAS_GO=true' in $lines)
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

def python-hook-fixture [root: path, ruff_code: int]: nothing -> path {
    ^git -C $root init --quiet
    write-fixture-file $root pyproject.toml "[project]\nname = 'fixture'\nversion = '0.1.0'\nrequires-python = '>=3.11'\ndependencies = []\n\n[tool.uv]\npackage = false\n"
    write-fixture-file $root uv.lock "version = 1\n"
    write-fixture-file $root app.py "value = 1\n"
    let bin = $root | path join bin
    write-exit-tool $bin ruff $ruff_code 'ruff output'
    for name in [complexipy ast-grep basedpyright uv] {
        write-exit-tool $bin $name 0
    }
    $bin
}

@test
def test-hook-fails-the-commit-when-a-check-fails [] {
    let root = make-fixture
    try {
        let bin = python-hook-fixture $root 1
        let result = run-quality-gate-with-env $root {PATH: ($env.PATH | prepend $bin)} hook python
        assert equal $result.exit_code 1 $'($result.stdout)\n($result.stderr)'
        assert (($result.stdout + $result.stderr) | str contains 'python hook checks failed: 2 of 5 checks failed') ($result.stdout + $result.stderr)
        assert ($result.stdout | str contains '`format:python:ruff` | `finding`')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-hook-lets-the-commit-through-when-every-check-passes [] {
    let root = make-fixture
    try {
        let bin = python-hook-fixture $root 0
        let result = run-quality-gate-with-env $root {PATH: ($env.PATH | prepend $bin)} hook python
        assert equal $result.exit_code 0 $'($result.stdout)\n($result.stderr)'
        assert ($result.stdout | str contains 'Summary: all 5 checks passed.') $result.stdout
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-hook-in-report-mode-warns-without-blocking [] {
    let root = make-fixture
    try {
        let bin = python-hook-fixture $root 1
        let result = run-quality-gate-with-env $root {
            PATH: ($env.PATH | prepend $bin)
            QUALITY_GATE_MODE: report
            QUALITY_GATE_REPORT_UNTIL: ((date now) + 10day | format date '%Y-%m-%d')
        } hook python
        assert equal $result.exit_code 0 $'($result.stdout)\n($result.stderr)'
        assert (($result.stdout + $result.stderr) | str contains 'REPORT-ONLY: python hook checks found 2 of 5 failed checks')
    } catch {|error|
        rm --recursive --force $root
        error make {msg: $error.msg}
    }
    rm --recursive --force $root
}

@test
def test-the-dev-shell-runs-the-tools-the-apps-ship [] {
    # `open` does not know the .lock extension and would return text.
    let flake = open --raw ($FLAKE | path join flake.lock) | from json
    let devenv = open --raw ($FLAKE | path join devenv.lock) | from json
    let shipped = $flake.nodes | get nixpkgs-quality-gate | get locked.rev
    let tested = $devenv.nodes | get --optional nixpkgs-quality-gate | get --optional locked.rev
    assert equal $tested $shipped 'devenv.lock and flake.lock must pin the same nixpkgs-quality-gate: the self-test would otherwise run other tool versions than the released apps'
    let declared = open ($FLAKE | path join devenv.yaml) | get inputs.nixpkgs-quality-gate.url
    assert ($declared | str ends-with $shipped) $'devenv.yaml must name the revision of flake.lock, got ($declared)'
}
