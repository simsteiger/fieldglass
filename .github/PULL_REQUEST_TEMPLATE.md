## Summary
- Describe what changed and why.

## Verification Checklist
- [ ] `swift build` completes with **0 Swift warnings**
- [ ] `swift test` passes 100%
- [ ] Engineering guardrails pass (no raw `@State` in `Sources/FieldglassApp/`, no `⌥Space`, no `.activateIgnoringOtherApps`)
- [ ] For UI / Metal shader changes: `./build/Fieldglass.app/Contents/MacOS/Fieldglass --gui-self-test /tmp/fg-selftest` passes and screenshots were visually audited
- [ ] No private sample IDs or institutional filesystem paths included
