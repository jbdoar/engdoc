# Presentation profiles and artifact formats

Profiles control presentation. Format adapters control external file
contracts. Do not combine them: changing a logo should not select an ERP
schema, and changing an ERP schema should not alter a PDF.

## Presentation profile

A profile directory contains `profile.json` and its assets:

```text
work/
  profile.json
  latex/
    header.tex
    company.sty
    logo.pdf
```

```json
{
  "name": "work",
  "latex_header": "latex/header.tex"
}
```

Select it with `#+ENGDOC_PROFILE: work`. The LaTeX header may load a class or
package, configure page geometry, and define title/header/footer behavior.
Keep paths inside the profile relative so the profile remains portable.

### Manifest keys

All keys except `name` are optional. Relative paths resolve against the
profile directory.

| Key | Meaning |
|-----|---------|
| `latex_header` | File inserted with `\input` in the PDF preamble. |
| `latex_compiler` | `xelatex`, `lualatex`, or `pdflatex`; default `engdoc-latex-compiler` (XeLaTeX). |
| `latex_class` | `{"name": ..., "header": "\\documentclass[...]{...}"}`. Registers an Org LaTeX class for the export and selects it. Sectioning follows Org's `article`. |
| `latex_metadata_commands` | Maps Org keywords to one-argument LaTeX commands, emitted after the header, for example `{"ENGDOC_REVISION": "SetRevision"}`. Any keyword works, including profile-specific ones. |
| `texinputs` | Directories prepended to `TEXINPUTS` for the LaTeX run. |
| `emacs_lisp` | File or list of Emacs Lisp files loaded before a PDF export. Trusted profiles only (see below). |
| `export_filters` | Maps Org filter names to functions, for example `{"table": ["my-table-filter"]}` adds to `org-export-filter-table-functions` during the PDF export only. A function that is already enabled globally is not added again. |

Project-local profiles live in `.engdoc/profiles/`. Shared or private profile
roots are listed in the `ENGDOC_PROFILE_PATH` environment variable
(colon-separated, as for `PATH`) or added to `engdoc-profile-directories`:

```elisp
(add-to-list 'engdoc-profile-directories "/path/to/private/profiles")
```

`make export` runs Emacs without your configuration, so pass shared roots
through the environment:

```sh
make export PROJECT=~/docs/project ENGDOC_PROFILE_PATH=/path/to/private/profiles
```

Profiles found through `ENGDOC_PROFILE_PATH` or `engdoc-profile-directories`
are trusted. A profile inside a project's `.engdoc/profiles/` may not use
`emacs_lisp`, so exporting a project from someone else cannot run its code.

## Output adapter

A BOM adapter resides at `bom/<name>/adapter.py` under a format root and
provides:

```python
def export(rows, output, metadata):
    # Write the exact external contract to output.
    ...
```

Select it with `#+ENGDOC_BOM_FORMAT: name`. Project-local adapters live in
`.engdoc/formats/`; shared roots are added to `engdoc-format-directories`.
Adapters receive normalized rows using the canonical fields documented in
`documents/project/export_bom.py`. They should map those values into the
external system rather than changing the Org schema.

Each production adapter should include a representative fixture and a test
that asserts exact sheet names, column order, types, required constants,
value mappings, and filename behavior. Treat the receiving system's import
template as a versioned interface contract.
