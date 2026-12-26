# Data files

How `agentfs merge-keys` puts two versions of a JSON, TOML, YAML or CSV file together. The reasons are in D13 in `docs/design.md`.

A merge by lines knows nothing of keys. Two new dependencies in one place of a `package.json` are a conflict for it, although they fit together. This program compares the files by their keys. It goes down to the values that both sides changed and copies all other text as it is, with its comments, order and spacing.

```bash
agentfs merge-keys json base own their
```

The other formats are `toml`, `yaml` and `csv`. The file `own` gets the result. The exit code is 1 when there is a conflict. Three more arguments are names for the versions, to use in messages.

`rebase` and `merge` run it for files with the names `*.json`, `*.jsonc`, `*.toml`, `*.yaml`, `*.yml`, `*.csv` and `*.tsv`, unless a rule of the workspace names something else. These rules use it for notebooks and one lock file as well, and not for the file `tsconfig.json`:

```bash
agentfs rules WORKSPACE '[
  {"path": "*.ipynb", "run": ["agentfs", "merge-keys", "json", "%O", "%A", "%B", "%S", "%X", "%Y"]},
  {"path": "Cargo.lock", "run": ["agentfs", "merge-keys", "toml", "%O", "%A", "%B", "%S", "%X", "%Y"]},
  {"path": "tsconfig.json", "run": ["git", "merge-file", "%A", "%O", "%B"]}
]'
```

## What comes out

| Part | Fits together | Conflict |
| --- | --- | --- |
| Map | Changes under different keys. Two new maps with the same key are merged key by key, also in the place of null | Both gave one key another value, or one side changed what the other one deleted |
| Table of TOML with a header | Changes in `[a]` and in `[a.b]`, and a new `[a]` above `[a.b]` | One side changed something in `[a.b]`, and the other one deleted `a` with all below it or made it something else than a table |
| List of maps that all have a different `id`, `uuid`, `key` or `name` | As in a map, with this value as the key | As in a map |
| Other lists | Items that one side added, changed, moved or deleted. When both add items at one place, those of `own` come first | Both replaced the same items, moved items, or added the same item at different places |
| Comment | It stays with the entry below it or on its line. In TOML, one with an empty line after it stays with the table above. In YAML, one below the last entry of a map or list stays there when it is further to the right than the key of that map or list | Both changed the comments of one entry |
| Anchor or tag of YAML | It is a part of the value after it | Both changed it, or one side deleted an anchor that the other one uses |

A table (CSV) is merged cell by cell:

| Part | Fits together | Conflict |
| --- | --- | --- |
| Row | Rows that one side added, deleted or moved, and changes in different cells of a row | Both gave a cell another value, or one side changed a row that the other one deleted |
| Column | Columns that one side added, deleted, moved or renamed. A row that the other side added has nothing in a new column | Both gave a column another name, or one side changed or added a value in a column that the other one deleted |

The column `id`, `uuid`, `key` or `name` says which row is which, or else the first column, when each row has another value in it. Without such a column, rows are the items of a list. A column with another name is the old one when most of its values stayed. The first row does not have to be a header.

A new entry comes after the one that it followed on its side, or in the place of the one that it replaced there. It gets the columns of the entries around it. A new `[a.c]` comes after `[a.b]` and all other tables that start with `a`.

An `id` says which item is which. When one side puts an item in and numbers all of them again, an item can have the `id` that another one had. If the other side then changed, added or deleted something under its old or its new `id`, the list is a conflict.

A conflict has a message for each place, such as `dependencies.react: "19.1.0" in own, "19.2.0" in their`. The file then has all that fits together, with the values of `own` in these places. After a `rebase` this is the version `merged` in the folder of the conflict.

At the end, the program reads its own result. When that does not have the values the merge decided on, the file is a conflict.

## When it merges by lines

These files go to `git merge-file`, and a message says why:

- One version is not valid, or has a key twice. In JSON, comments and a comma after the last entry are fine.
- In TOML, other tables are between the items of one `[[list]]`.
- In YAML, it has several documents, directives such as `%YAML 1.2`, keys after a question mark, two anchors with one name, a pair such as `[a: 1]` in a list, or an anchor or tag before a key or the whole file.
- In a table, a row has more or fewer cells than the first one, there is an empty line between rows, or text follows a closing quote.
- One version is larger than 16 MB, has more than 500,000 values, or has more than 200 maps and lists inside each other. A table can have 10,000 columns, and 2,000,000 cells from the first change to the last.

## Limits

- The items of most lists have no names, so the program has to find the old item for a new one. When there are as many new items at one place as old ones, they belong together in turn. If not, a map belongs to the only one that it is like. Two maps are alike when at least half of their entries are the same. An entry with a map or list in it counts for the part of that which is the same.
- When one side writes `a = { b = 1 }` as a table with a header and the other one changes it, that is a conflict. So is a map or list of YAML that both changed when it has brackets on one side only.
- A table is a conflict when it is not clear which columns are the same, for example after a side swapped two columns with the same values.
- A column whose name and most values changed is a new one. Its values go with a row that the other side deleted, without a conflict.
- Without a column that tells the rows apart, a row that a side both moved and changed is a deleted one and a new one. The other side's values in a new column go with the deleted one.
- Two changes under different keys can still be wrong together, such as a new name and an old use of it.
