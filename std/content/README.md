# Markdown collections

`@content.load` reads selected files once. It returns an immutable collection
that a server and a static export can share.

```tky
record Guide {
  title : String,
  rank : Int
} deriving (Schema)

fn earlier : @content.Entry Guide -> @content.Entry Guide -> Bool
fn earlier a b = a.frontmatter.rank < b.frontmatter.rank

fn guides : String -> @content.Collection Guide ! [IoError] with { Fs, Mut }
fn guides root =
  @content.load Guide.schema (@content.Source {
    root = root,
    include = @array.fromList ["**/*.md"],
    exclude = @array.fromList ["drafts/", "**/private-*.md"]
  })
```

Use `@content.source root` to select all Markdown files. Include patterns
match paths relative to the root. Exclusions use gitignore rules, including
negation. The loader skips symlinks. It reads only matching regular files.

Enclose YAML front matter in `---` lines. The loader checks it against the
supplied schema and raises `IoError` with the file and line on failure.
For schema errors, the diagnostic identifies the top-level field or the
start of the header when the field is missing.

## Select entries

A slug is the relative path without the `.md` suffix. For example,
`guide/start.md` has slug `guide/start` and depth 2.
`@content.list pages (\_ -> true)` returns every entry in directory order.
Each entry has a slug, typed front matter and a heading list.
`@content.get pages "guide/start"` returns an optional page with the entry
and the Markdown blocks from `std/ui`.

```tky
let inGuide = @content.and (@content.under "guide") (@content.maxDepth 2)
let entries = @content.list pages inGuide
let ordered = @content.sort earlier entries
```

Use `depth` for an exact depth. `pathGlob "api/*"` compiles a glob and can
raise `GlobError`. `pathMatches` accepts a compiled `std/regex` expression.
Combine predicates with `@content.and`, `@content.or` and `@content.not`.
Use `group` to map string keys to entry arrays.

## Mount the pages

Pass the collection, a `@ui_web.UrlFormat` and a layout function to
`@content.markdownRouter`. The layout receives a page and returns HTML.
The router formats Markdown links before it calls the layout. Render the
blocks with `@ui.markdownBlocksToUiNode` or an equivalent escaping renderer.

```tky
let guides = @content.markdownRouter pages format layout
let router = @http_server.routerMount parent "/guides" guides
```

The router uses `index.md` as the home page when available. Otherwise it
lists links to the entries. Use `markdownRouterWithIndex` to supply a list
layout before the detail layout. Mount specific routes before the collection,
which uses a wildcard to serve nested slugs.

Project entries into `@nav.NavItem` from `std/content_nav`. Use the same
projection with `@nav.menu` and `@content.searchIndex`. The index includes
titles, sections, descriptions, URLs and headings. `@nav.neighbors` returns
the previous and next items for a slug in menu order.
