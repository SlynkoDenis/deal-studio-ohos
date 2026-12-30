import { fileIo as fs } from '@kit.CoreFileKit'

export function ensureDir(path: string): void {
  try { fs.mkdirSync(path, true) } catch (_e) {}
}

export function readText(path: string): string {
  try {
    let stat = fs.statSync(path)
    if (stat.size === 0) { return '' }
    return fs.readTextSync(path)
  } catch (_e) { return '' }
}

/** Write a small whole file atomically (temporary file in the same directory, then rename). */
export function writeTextAtomic(path: string, text: string): void {
  let temp = path + '.tmp'
  let file: fs.File | null = null
  try {
    file = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
    fs.writeSync(file.fd, text)
    try { fs.fsyncSync(file.fd) } catch (_e) {}
    fs.closeSync(file)
    file = null
    fs.renameSync(temp, path)
  } finally {
    if (file !== null) { fs.closeSync(file) }
  }
}
