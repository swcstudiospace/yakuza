# Project State: Yakuza

- Milestone: v1.0 Foundation. Its code is landed; the phases that follow it in
  ROADMAP.md have landed as code too, and a phase is marked complete there only
  when its own success criteria are evidenced.
- Current position (2026-12-26): main carries PRs #1 to #27. In place: the
  repository and merge gates (#1, #6, #14), the threat model (#2), the verdict
  core and service (#3), the Rattle proof CI on GitHub-hosted runners (#5,
  #22), the guest agent's verdict gate and deny-by-default policy (#7, #9),
  the gated guest image (#8), the tamper-evident ledger (Phase 7: plans 07-01
  to 07-03, PRs #11, #12, #13, and the wave-2 ledger commits in #27), the
  two-chain anchoring (#16 to #19) and deploy admission and revocation (#23
  to #25).
- Phase 2 (Kata baseline on KVM) is still blocked on root setup on the build
  host by the owner. Several later phases' success criteria call for runtime
  evidence (a baseline suite run, a KVM guest run) that has not been recorded,
  so their ROADMAP checkboxes stay open until it is. Phase 1's second
  criterion is also not met as written while the owner's merge-on-green-CI
  ruling (2026-12-25, review leg skipped) stands.
- Finish-list (Realm Fix + Yakuza Finish programme, Wave 3, 2026-12-25/26):
  PR #14 (CI gate hardening) and PR #27 (ledger wave 2) merged on green CI
  under that ruling; no 5/5 claimed. feat/agent-verdict-gate wave 2 was
  verified fully superseded by main and retired (archive tag
  archive/feat-agent-verdict-gate-wave2). The fix/agent-confine residuals were
  verified landed or net-zero and retired (archive tag
  archive/fix-agent-confine-residual). PR #6 was merged by the owner-side
  flow (536944411).
- Decisions D1 to D3 are settled (PROJECT.md).
- Tracking: this .planning record is the record for Yakuza. (The earlier
  "Linear and Notion: not synced" line is dropped; write-backs go against the
  repo record only.)
