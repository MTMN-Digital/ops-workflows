#!/usr/bin/env node
// Asserts an esc() helper escapes the full attribute-safe set & < > " ' ` / =
//
// Escaping only & < > is safe for text nodes and unsafe everywhere else. These dashboards
// interpolate into HTML attributes, where an unquoted or single-quoted attribute lets a
// payload break out on a backtick, a slash or an equals sign without ever needing a "<".
// That is the stored-XSS rule in the studio's house instructions, checked here so a future
// edit that trims the character class fails CI instead of shipping.
//
// Usage: node guard-esc.mjs <file.js> [...more files]
import { readFileSync } from "node:fs";

const REQUIRED = ["&", "<", ">", '"', "'", "`", "/", "="];
const files = process.argv.slice(2);
if (!files.length) {
  console.error("usage: guard-esc.mjs <file.js> [...]");
  process.exit(2);
}

let bad = 0;
for (const file of files) {
  let src;
  try {
    src = readFileSync(file, "utf8");
  } catch {
    console.error(`FAIL  ${file}: not found`);
    bad++;
    continue;
  }
  // Matches `esc = s => String(s).replace(/[...]/g` in either const or function form, and
  // captures the character class so the assertion is about the characters themselves rather
  // than an exact byte match on a regex that is allowed to be reformatted.
  const m = src.match(/esc\s*=[\s\S]{0,200}?\.replace\(\/\[([^\]]*)\]\/g/);
  if (!m) {
    console.error(`FAIL  ${file}: no esc() replace(/[...]/g) found`);
    bad++;
    continue;
  }
  const cls = m[1].replace(/\\/g, "");
  const missing = REQUIRED.filter((c) => !cls.includes(c));
  if (missing.length) {
    console.error(`FAIL  ${file}: esc() does not escape ${missing.join(" ")}`);
    bad++;
  } else {
    console.log(`PASS  ${file}: esc() escapes ${REQUIRED.join(" ")}`);
  }
}
process.exit(bad ? 1 : 0);
