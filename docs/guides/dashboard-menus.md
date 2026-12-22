# Menus and shortcuts in the dashboard

Every object in the dashboard (a table row, a tile, a KPI card, a chart point, a sidebar link, a page's title, a JSON
value) has a menu with what you can do to it.

## Open it

| How | Where |
|---|---|
| Right click | on the object; the menu opens at the pointer |
| Long press | on a touch screen |
| Menu key or `Shift+F10` | on the focused object |
| The "…" button | at the end of a row, in the corner of a card or tile, right of a page's title |

All of them open the same list. Rows and cards that only have the built-in actions show their "…" when you point at or
focus them.

`Shift` + right click opens the browser's own menu. So does a right click or a long press on a text field, on selected
text and where there is nothing to do.

## What is in it

- The most used action comes first, then the related ones, then copying. Destructive actions are last, in red.
- A row adds **Open**, **Open in new tab**, **Copy link** and **Copy ID** when they apply.
- An action that cannot run right now stays in the list, dimmed, with the reason under it.
- A destructive action asks first, and asks you to type the name when it cannot be undone. One that can be undone runs
  at once and shows **Undo** for 8 seconds.

On a chart, the menu is about the point you clicked: **Copy value** and **Copy label**, and in an insight **Save as
cohort** for its users.

## Keys

| Key | Does |
|---|---|
| `j` / `k`, arrows | move between the rows of a table |
| `Enter` | open the focused row |
| `Ctrl+K` (`⌘K` on macOS) | search every page and action |
| `?` | list every shortcut |

Menus show the shortcut of an action next to it.

## Motion

Menus, dialogs, switches and numbers move on short springs. To turn all motion off, turn on "reduce motion" in your
operating system; the dashboard follows it.
