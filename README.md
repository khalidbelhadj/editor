# kit

A code editor written in Zig, drawn with SDL3's GPU API.

## To do

- **Rethink M-x and settings.** Today every setting has its own M-x command to toggle
  it (`toggle-wrap-lines`, `cycle-whitespace`, ...). Instead, M-x could map straight onto
  settings: pick a setting, then type or pick its value, checked against the setting's
  type (a bool, a number in range, one of a choice's values) before it's taken.
  `set-setting` already does part of this. Still to decide: whether those toggles stay
  as shortcuts, and whether settings should be grouped by feature (a feature as the
  settings that belong together, plus the code reading them) or stay one flat list.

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
