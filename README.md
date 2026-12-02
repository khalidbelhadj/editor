# kit

A code editor written in Zig, drawn with SDL3's GPU API.

## Code style

Written to be read:

- **Explicit names.** A long name that says what something is beats a short one you
  have to look up.
- **Long is fine if it reads well.** Functions and files don't have to be short. Split
  one up only when the parts make sense on their own (a frame's update and its drawing,
  say), not just to make it shorter.
- **Group values that travel together** into a struct, when it makes sense: a long list
  of the same few drawing parameters, for example.
- **Doc comments you can read without much context:** what the thing is and why, in
  plain words.
- **Sections** are blocked off with a separator, so a long file reads as a table of
  contents:

  ```zig
  // ---- Indent guides and whitespace marks ----
  ```

## To do

- **Variables per buffer and per language.** Each variable has one value for the whole
  editor today (see `src/editor/variables.zig`). Next: a value can be set for one
  language or one buffer too, looked up buffer, then language, then global, then the
  default (wrap lines in Markdown, not in Zig).

- **A directory view you can edit, like a text view.** The directory listing (dired)
  should work almost like a file: move around, select and search (C-s) in it as in any
  text, and edit it to change the directory: rename a file by editing its name, delete
  by deleting its line, then save to apply.

- **Fully featured git.** Today git status shows the changes and opens diffs. It should
  also stage and unstage (whole files and single changes), commit, see and switch
  branches, pull and push, browse the history, and blame.

- **Markdown as rich text (big, but important).** Edit Markdown as formatted text:
  headings, bold and italics, lists, links, code blocks and tables shown as they'll look,
  while still editing the same text underneath.
