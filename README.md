# regexp

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/regexp/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/regexp/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Bounded, leftmost-first regular expressions for V. The pure-V engine supports
an explicit RE2 subset with strict UTF-8 or raw-byte input, ASCII case folding,
named captures, and reusable workspaces. Backreferences and lookaround are
not supported.

## Installation

```sh
v install https://github.com/radoxv/regexp
```

For git checkouts, place `base`, `memory`, and `regexp` in `VMODULES`. The
[CI workflow](https://github.com/radoxv/regexp/blob/main/.github/workflows/ci.yml)
lists the dependency pins.

## Quick Start

```v
module main

import base.context
import base.errors
import regexp

fn main() {
	mut p := regexp.compile('[a-z]+', regexp.CompileOptions{
		encoding: .strict_utf8
		case_fold: .disabled
	}, regexp.limits_untrusted_pattern()) or {
		message := err.msg()
		eprintln(message)
		errors.destroy_error(err)
		exit(1)
	}
	defer { p.destroy() }
	mut w := regexp.new_match_workspace(&p, .match_and_find, regexp.exec_limits_untrusted()) or {
		eprintln(err.msg())
		errors.destroy_error(err)
		exit(1)
	}
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	mut input := 'count=12'.bytes()
	defer { unsafe { input.free() } }
	result := regexp.find(&p, mut w, &ctx, input, 0, .none) or {
		eprintln(err.msg())
		errors.destroy_error(err)
		exit(1)
	}
	assert result.status.is_matched()
	assert result.span.end == 5
}
```

See the runnable [named-capture example](examples/basic/main.v).

## Modules

[`regexp`](docs/modules/regexp.md) is the only runtime module. It does not
depend on either V's `regex` module or an external engine.

## Documentation

- [API and supported syntax](docs/modules/regexp.md)
- [Ownership, concurrency, and cursor lifetime](docs/ownership-lifetime.md)
- [Release policy](docs/release.md)

## Verification & Development

Run `make test` for native tests, an example, committed golden vectors and the
bounded local reference. `make oracle` also compares with Go 1.26 and runs the
deterministic generator. `make lsan`, `make tsan`, and `make windows-check`
check native memory safety, concurrency, and Windows compatibility separately.

DRIFT: **1 contract / 10 cases**. `make drift-bridge` runs the draft contract
suite; `make drift-gate` additionally requires the owner's approval.

## Community & Support

Use [Issues](https://github.com/radoxv/regexp/issues) for bugs and suggestions
and the [security policy](.github/SECURITY.md) for private reports.

## License

[MIT](LICENSE).
