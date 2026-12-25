# Navigation for ordered pages

Use `menu` to project ordered entries into an array of `NavItem` records.
The projection supplies a slug, title, section and description for each page.
Both Markdown guides and API documentation can use the same records.

`neighbors items slug` returns a pair of optional items. The first item is
the previous page. The second item is the next page. A missing slug returns
`(None, None)`.
