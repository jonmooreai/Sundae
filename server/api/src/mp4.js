// Just enough of the MP4 format to check a clip: that it is one, how long it runs, and that the
// phone took out where it was filmed.

function view(bytes) {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
}

function name(bytes, at) {
  return String.fromCharCode(bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]);
}

/** The first box of `type` directly inside [start, end), as the range of its contents. */
function findBox(bytes, start, end, type) {
  const v = view(bytes);
  let at = start;
  while (at + 8 <= end) {
    let size = v.getUint32(at);
    let header = 8;
    if (size === 1) {
      if (at + 16 > end) return null;
      size = Number(v.getBigUint64(at + 8));
      header = 16;
    } else if (size === 0) {
      size = end - at;
    }
    if (size < header || at + size > end) return null;
    if (name(bytes, at + 4) === type) return { start: at + header, end: at + size };
    at += size;
  }
  return null;
}

/** The movie's length in seconds from its header, or null when the bytes aren't an MP4 movie. */
export function mp4Seconds(bytes) {
  if (bytes.length < 16 || name(bytes, 4) !== 'ftyp') return null;
  const moov = findBox(bytes, 0, bytes.length, 'moov');
  const mvhd = moov && findBox(bytes, moov.start, moov.end, 'mvhd');
  if (!mvhd || mvhd.end - mvhd.start < 20) return null;
  const v = view(bytes);
  const version = bytes[mvhd.start];
  if (version === 1 && mvhd.end - mvhd.start < 32) return null;
  const timescale = version === 1 ? v.getUint32(mvhd.start + 20) : v.getUint32(mvhd.start + 12);
  const duration = version === 1 ? Number(v.getBigUint64(mvhd.start + 24)) : v.getUint32(mvhd.start + 16);
  return timescale ? duration / timescale : null;
}

/** Whether the movie's details still say where it was filmed: the QuickTime location key or the
 * older ©xyz box, anywhere in its header. */
export function mp4HasLocation(bytes) {
  const moov = findBox(bytes, 0, bytes.length, 'moov');
  if (!moov) return false;
  const header = bytes.subarray(moov.start, moov.end);
  return includes(header, [0xa9, 0x78, 0x79, 0x7a]) || includes(header, [...'location.ISO6709'].map((c) => c.charCodeAt(0)));
}

function includes(bytes, needle) {
  outer: for (let i = 0; i + needle.length <= bytes.length; i++) {
    for (let j = 0; j < needle.length; j++) if (bytes[i + j] !== needle[j]) continue outer;
    return true;
  }
  return false;
}
