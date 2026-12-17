#!/usr/bin/env node

import {
  cpSync,
  existsSync,
  lstatSync,
  readdirSync,
  realpathSync,
  rmSync,
} from 'node:fs'
import { resolve, sep } from 'node:path'

const bundleRoot = resolve(process.argv[2] ?? '')
const nodeModules = resolve(bundleRoot, 'node_modules')

if (!existsSync(nodeModules)) {
  throw new Error(`node_modules directory is missing: ${nodeModules}`)
}

function findExternalLink(directory) {
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const candidate = resolve(directory, entry.name)
    const metadata = lstatSync(candidate)
    if (metadata.isSymbolicLink()) {
      let target
      try {
        target = realpathSync(candidate)
      } catch {
        target = undefined
      }
      const relative = candidate.slice(nodeModules.length + 1)
      if (relative.split(sep).includes('.bin')) {
        return { candidate, kind: 'bin', target }
      }
      if (target === undefined || !target.startsWith(nodeModules + sep)) {
        return { candidate, kind: 'external', target }
      }
      continue
    }
    if (metadata.isDirectory()) {
      const nested = findExternalLink(candidate)
      if (nested !== undefined) return nested
    }
  }
  return undefined
}

let materialized = 0
let removedBins = 0
for (;;) {
  const link = findExternalLink(nodeModules)
  if (link === undefined) break

  if (link.kind === 'bin') {
    rmSync(link.candidate, { force: true, recursive: true })
    removedBins += 1
    continue
  }

  if (link.target === undefined || !existsSync(link.target)) {
    throw new Error(`broken workspace link in runtime bundle: ${link.candidate}`)
  }

  const source = realpathSync(link.candidate)
  const sourceMetadata = lstatSync(source)
  const nestedNodeModules = resolve(source, 'node_modules')
  rmSync(link.candidate, { force: true, recursive: true })
  cpSync(source, link.candidate, {
    recursive: sourceMetadata.isDirectory(),
    dereference: true,
    filter: (candidate) =>
      candidate === source ||
      (candidate !== nestedNodeModules &&
        !candidate.startsWith(nestedNodeModules + sep)),
  })
  materialized += 1
}

console.log(
  `Materialized ${materialized} external workspace links; removed ${removedBins} package bin links`,
)
