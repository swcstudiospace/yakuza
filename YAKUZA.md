# Yakuza

Yakuza is a hardened fork of [Kata Containers](https://github.com/kata-containers/kata-containers):
the runtime that Realm sandboxes will deploy into. It adds a deny-by-default security core
written and proved in Rattle, a tamper-evident ledger, and on-chain control over what runs.

It is at the foundation stage. Today the code is upstream Kata; nothing here is more secure
than upstream yet. See the [specification](.planning/PROJECT.md), the
[requirements](.planning/REQUIREMENTS.md), the [roadmap](.planning/ROADMAP.md) and the
[threat model](.planning/threat-model.md).

## What is not claimed

Without Intel TDX or AMD SEV-SNP hardware, the host's administrator can read guest memory.
Ledgers and chains record and govern; they do not encrypt memory.

## Merging

Every change lands by pull request. It merges only with green `Yakuza CI` and a 5/5
score from Muse review.

## Following upstream

```sh
git remote add upstream https://github.com/kata-containers/kata-containers.git
git fetch upstream
git switch -c sync/upstream main
git merge upstream/main
```

Most of upstream's GitHub workflows are removed in this fork. The build checks and the
security scans are kept; they differ from upstream mainly in which runners they use.
When a merge reports the removed ones as
"deleted by us", keep them deleted. Open the sync as a normal pull request.

Pull requests from this fork must target `swcstudiospace/yakuza`, not the upstream
repository, which GitHub offers by default for forks.

## Licence

Apache-2.0, as upstream. Upstream copyright notices are kept.
