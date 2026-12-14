# foo2zjs tools

Copied unchanged from foo2zjs, https://github.com/OpenPrinting/foo2zjs at
commit 3bab462024694eb292d9f6a9ea8db97c9db9a342, by Rick Richardson and
contributors. foo2zjs is distributed under the GNU General Public License,
version 2 or later (see the foo2zjs README; `zjsdecode.c` and
`xqxdecode.c` carry the notice themselves, `arm2hpdl.c`, `zjs.h` and `xqx.h`
are covered by the package-wide statement).

- `zjsdecode.c`, `xqxdecode.c`, `zjs.h`, `xqx.h`: decoders used by the tests.
- `arm2hpdl.c`: adds HP's download header to P1005/P1006 firmware when it
  comes as a bare ARM ELF image.

No firmware, colour profiles or other non-free files from foo2zjs are
included here.
