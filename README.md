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
