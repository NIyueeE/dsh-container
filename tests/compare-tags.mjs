#!/usr/bin/env node
// Compare the newest upstream dsh-v* tag with this repository's newest tag.
// Input: UPSTREAM_TAGS / SELF_TAGS (newline-separated full tag names).
// Output: JSON {upstream, self, upNewer, pending, skipped, missing} for upstream-tag.yml:
//   - pending: upstream tags newer than this repository's newest tag (semver
//     ascending), i.e. every tag still missing from the current release window;
//   - skipped: pending minus the newest upstream tag — the intermediate tags
//     the newest-only auto-release policy leaves unmirrored (reported so they
//     can be backfilled explicitly).
//   - missing: upstream tags absent from this repository and newer than its
//     previous-newest tag (semver ascending). This is the bounded window of
//     tags that could have been skipped in the most recent transition; it is
//     what keeps a skipped tag visible after the newer release has closed its
//     tracker issue, without scanning the whole historical backlog.
// Kept as a module (not inline in the workflow) so the ordering logic has one
// implementation and can be unit-tested.
import { key, newest } from './semver.mjs'

function parse(value) {
  return [...new Set((value ?? '').split('\n').map((tag) => tag.trim()).filter(Boolean))]
}

const upstream = parse(process.env.UPSTREAM_TAGS)
const self = parse(process.env.SELF_TAGS)
const up = newest(upstream.join('\n'))
const selfTag = newest(self.join('\n'))
const selfKey = key(selfTag) ?? ''
const upNewer = up !== '' && up !== selfTag && key(up) > selfKey
const pending = upstream
  .map((tag) => [key(tag), tag])
  .filter(([k]) => k !== null && k > selfKey)
  .sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0))
  .map(([, tag]) => tag)
const skipped = pending.filter((tag) => tag !== up)
const selfKeys = self
  .map(key)
  .filter((k) => k !== null)
  .sort()
const windowFloor = selfKeys.length >= 2 ? selfKeys[selfKeys.length - 2] : (selfKeys[0] ?? '')
const selfSet = new Set(self)
const missing = upstream
  .filter((tag) => !selfSet.has(tag) && (key(tag) ?? '') > windowFloor)
  .sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0))

process.stdout.write(JSON.stringify({ upstream: up, self: selfTag, upNewer, pending, skipped, missing }))
