# gettext (tools-only subset)

Static musl build of the GNU gettext 1.0 command-line tools.

## Shipped (18 tools + their man pages)

`gettext ngettext envsubst msgattrib msgcat msgcmp msgcomm msgconv msgen
msgexec msgfilter msgfmt msggrep msginit msgmerge msgunfmt msguniq xgettext`

## Deliberately not shipped

- **Locale archive / runtime libintl data**: musl supports only the `C` and
  `C.UTF-8` locales natively; glibc-style locale archives would be dead
  weight. A separate `musl-locales` package would own that, if wanted.
- **`share/gettext` data files (ITS rules, styles, PO templates)**: without
  them there is no XML/ITS support in either direction, and both fail
  closed instead of producing a placeholder:
  `xgettext --language=XML file.xml` exits 1 with `language 'XML' unknown`,
  `msgfmt --xml -l id --template=app.metainfo.xml` exits 1 with
  `cannot locate ITS rules`.
- **`libexec/gettext/{user-email,project-id}` and
  `share/gettext/projects/team-address`**: `msginit` would fall back to
  `EMAIL@ADDRESS` placeholders (and on musl it also needs a language locale,
  which only C/C.UTF-8 systems do not provide).
- **Maintainer helpers** (`gettextize`, `autopoint`, ...) and the LLM
  pretranslation tools (`msgpre`, `spit`).

## Consumer contract

This package is a **tools subset**. Other packages must not assume full
gettext functionality (data files, XML/ITS extraction, locale runtime).
The first consumer that needs those must extend this package or depend on
a separate data package.
