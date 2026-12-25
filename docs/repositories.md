# Git repositories

What `rebase` and `merge` do with a `.git` folder in a view. The reasons are in D12 in `docs/design.md`.

A repository is one unit. When only one side changed it, the other side gets its files like any others. When both did, `rebase` lets git merge the two in the view. This also works for submodules and for repositories in a folder of the view. A `merge` then finds nothing left to decide.

## What comes out

| Part | After a rebase |
| --- | --- |
| HEAD | On the branch that the view had. It ends at a commit that contains the commits of both sides: one of the two, or a new merge commit as from `git pull`. When only the parent moved HEAD, the view follows it |
| Other references | As on the side that made, moved or deleted them. What one side deleted comes back when the other one went on with it |
| Branches that both moved | At a commit that contains the commits of both, like HEAD |
| Branches of a remote that both moved | The newer one |
| Tags that both moved | The one of the view, and a conflict |
| Stashes | The new ones of the view, then the new ones of the parent, then the old ones that both still have |
| Notes | Joined with `git notes merge`. Two texts about one commit are a conflict |
| Index | What was staged on either side is still staged |
| Files of the project | Merged one by one like all files, with the uncommitted changes of both sides. A file that both sides had committed gets the version of the new commit |
| Linked worktrees | Their files come one by one like all files. When a branch would move that is checked out in one, the rebase answers `GitFailed` and names both. The files there would seem to undo the new commits |
| Shallow clones | A side that fetched more or less of the history decides where it ends. When both did, it ends at the later commit |
| Objects | Those of both sides. What one side packed or deleted goes, unless the result needs it |
| Settings | A key that only one side changed is as that side has it. Of a key that both changed, the value of the view |
| Reflogs | Those of the view |
| Hooks and other files in `.git` | Merged one by one like all files |

A new merge commit has the name and address from the settings of the view, or else those that git used there last.

After the `merge`, HEAD of the parent is on the same branch as HEAD of the view.

## When commits clash

The rebase reports `.git` as a conflict, and its message names the files. The view is in the middle of a merge, as after `git merge`. Put the files in order, then finish it:

```bash
git add --all
git commit
agentfs resolve WORKSPACE VIEW
```

No commit gets lost. One that did not come together with the others has a name under `refs/agentfs` in the view, such as `refs/agentfs/main/heads/feature` for the branch `feature` of the view `main`. The message of the conflict says on which branch to run `git merge agentfs/main/heads/feature`. The next rebase after that removes the name.

## When git cannot merge

These errors name the `view` and the `path`. Both views stay as they were.

| Error | Meaning | Way out |
| --- | --- | --- |
| `GitBusy` | A git command held the lock file in `path` for more than 2 seconds, or was killed and left it there. Without a lock file, the repository changed again and again while git merged it | Wait, or delete the lock file |
| `GitUnfinished` | The `view` is in the middle of a merge, a rebase or the like. A `merge` needs that finished in the child, because nobody would go on with it in the parent. A `rebase` needs it finished when git has to merge | Finish it, or give it up with `--abort` |
| `GitFailed` | git did not get to a result. `message` has the reason | Repair the repository, or merge by hand |

## Merge by hand

A rule without a program leaves the commits to an agent or person. It replaces the rules that the workspace had, so name these again as well.

```bash
agentfs rules WORKSPACE '[{"path": ".git"}]'
```

HEAD, the index and the branches of the view then stay as they are, and `.git` is a conflict. The references that the parent changed come under `refs/agentfs`. The files of the parent come as well, and git shows them as changes that nobody committed. Commit them or take them back, then merge:

```bash
git merge agentfs/main/heads/main
agentfs resolve WORKSPACE VIEW
```

## Limits

- git cannot have a branch `one` beside a branch `one/more`. When each side has one of the two, the view keeps its own, and the other gets a name under `refs/agentfs`.
- git and the daemon can disagree about which file got which new name. The file then shows as changed.
- A new view starts without the locks of git commands that ran when it was made. The daemon looks in the repository at the top of the view and in its submodules. In other repositories, the locks stay until somebody deletes them.
- A repository with a link in place of one of the files of git, such as `config`, answers `GitFailed`. git would follow it to a file of the host.
- So does a clone that borrows its objects from another folder (`git clone --shared`), because git gets only what is in the repository itself.
