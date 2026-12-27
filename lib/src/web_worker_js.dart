/// JavaScript run inside a dedicated Web Worker. It owns one WebAssembly
/// instance and all C pointers of one TinyAsr or LanguageDetector, so closing
/// or terminating the worker reclaims every native allocation.
const webWorkerScript = r'''
'use strict';
let x = null, MEM = null, M = 0, L = 0, ERR = 0;
const sessions = new Map(), files = new Map();
let nextId = 1;

const bytes = () => new Uint8Array(MEM.buffer);
function str(p) {
  if (!p) return '';
  const m = bytes();
  let e = p;
  while (m[e]) e++;
  return new TextDecoder().decode(m.subarray(p, e));
}
function allocBytes(u8) {
  const p = x.tinyasr_alloc(u8.length);
  bytes().set(u8, p);
  return p;
}
function withBuf(u8, f) {
  const p = allocBytes(u8);
  try { return f(p); } finally { x.tinyasr_dealloc(p, u8.length); }
}
function withStr(s, f) {
  if (s == null || s === '') return f(0);
  return withBuf(new TextEncoder().encode(s + '\0'), f);
}
function withPcm(a, f) {
  if (!a || a.length === 0) return f(0);
  const p = x.tinyasr_alloc(a.length * 4);
  try {
    new Float32Array(MEM.buffer, p, a.length).set(a);
    return f(p);
  } finally {
    x.tinyasr_dealloc(p, a.length * 4);
  }
}
function context(fn, ctx) {
  if (!ctx) return;
  return withStr(ctx.title, t => withStr(ctx.description, d => withStr(ctx.caption, c => fn(t, d, c))));
}
function readEvents(p) { return p ? str(p) : '[]'; }

async function loadWasm(urls) {
  const imports = { env: { now: () => performance.now() / 1000 } };
  const errors = [];
  for (const url of urls) {
    try {
      const r = await fetch(url);
      if (!r.ok) { errors.push('HTTP ' + r.status + ' ' + url); continue; }
      const b = new Uint8Array(await r.arrayBuffer());
      if (!WebAssembly.validate(b)) { errors.push('unsupported wasm ' + url); continue; }
      const inst = new WebAssembly.Instance(new WebAssembly.Module(b), imports);
      return inst.exports;
    } catch (e) {
      errors.push(String(e && e.message || e));
    }
  }
  throw new Error('Could not load tinyasr WebAssembly: ' + errors.join('; '));
}

function freeAll() {
  if (!x) return;
  for (const s of sessions.values()) x.tinyasr_session_free(s);
  for (const f of files.values()) x.tinyasr_file_free(f);
  sessions.clear();
  files.clear();
  if (M) { x.tinyasr_free(M); M = 0; }
  if (L) { x.tinylid_free(L); L = 0; }
  if (ERR) { x.tinyasr_dealloc(ERR, 512); ERR = 0; }
}

async function run(op, a, filesIn, pcm) {
  if (op === 'initAsr') {
    x = await loadWasm(a.wasmUrls);
    MEM = x.memory;
    ERR = x.tinyasr_alloc(512);
    const para = filesIn.length > 2 ? filesIn[2] : null;
    try {
      const m = withBuf(filesIn[0], (ap) => withBuf(filesIn[1], (vp) =>
        x.tinyasr_load(ap, filesIn[0].length, vp, filesIn[1].length, ERR, 512)));
      if (!m) throw new Error(str(ERR) || 'Could not load model');
      M = m;
      if (para) {
        const ok = withBuf(para, pp => x.tinyasr_set_para(M, pp, para.length, ERR, 512));
        if (ok !== 1) throw new Error(str(ERR) || 'Could not load paragraph model');
      }
      x.tinyasr_set_threads(M, 1);
    } catch (e) {
      freeAll();
      throw e;
    }
    const langs = [];
    for (let i = 0; i < x.tinyasr_lang_count(M); i++) langs.push(str(x.tinyasr_lang(M, i)));
    return JSON.stringify({ languages: langs, version: x.tinyasr_version() });
  }
  if (op === 'initDetector') {
    x = await loadWasm(a.wasmUrls);
    MEM = x.memory;
    try {
      L = withBuf(filesIn[0], mp => x.tinylid_load(mp, filesIn[0].length));
      if (!L) throw new Error('Not a tinylid model');
      const okVad = withBuf(filesIn[1], vp => x.tinylid_set_vad(L, vp, filesIn[1].length));
      if (okVad !== 0) throw new Error('Not a Silero VAD model');
      x.tinylid_set_threads(L, 1);
    } catch (e) {
      freeAll();
      throw e;
    }
    x.tinylid_set_threads(L, 1);
    const langs = [];
    for (let i = 0; i < x.tinylid_num_languages(L); i++) {
      const code = str(x.tinylid_language(L, i));
      if (code !== 'nospeech') langs.push(code);
    }
    return JSON.stringify(langs);
  }
  if (op === 'newFile') {
    const id = nextId++;
    withStr(a.language, lang => {
      const f = x.tinyasr_file_new(M, lang, a.beam, ERR, 512);
      if (!f) throw new Error(str(ERR) || 'Could not create file');
      context((t, d, c) => x.tinyasr_file_set_context(f, t, d, c, a.contextScore || 0), a.context);
      files.set(id, f);
    });
    return id;
  }
  if (op === 'pushFile') {
    const f = files.get(a.id);
    if (!f) throw new Error('Unknown or closed file');
    const words = [];
    if (pcm && pcm.length > 0) withPcm(pcm, p => x.tinyasr_file_push(f, p, pcm.length));
    if (a.last) x.tinyasr_file_finish(f);
    for (let r; (r = x.tinyasr_file_next(f));) words.push(...JSON.parse(str(r)));
    return JSON.stringify({ words, position: x.tinyasr_file_position(f) });
  }
  if (op === 'freeFile') {
    const f = files.get(a.id);
    if (f) { files.delete(a.id); x.tinyasr_file_free(f); }
    return null;
  }
  if (op === 'newSession') {
    const id = nextId++;
    withStr(a.language, lang => {
      const s = x.tinyasr_session_new(M, lang, x.tinyasr_clock(), a.beam, a.lowCpu ? 1 : 0, ERR, 512);
      if (!s) throw new Error(str(ERR) || 'Could not create session');
      context((t, d, c) => x.tinyasr_session_set_context(s, t, d, c, a.contextScore || 0), a.context);
      sessions.set(id, s);
    });
    return id;
  }
  if (op === 'pushSession') {
    const s = sessions.get(a.id);
    if (!s) throw new Error('Unknown or closed session');
    if (!pcm || pcm.length === 0) return '[]';
    return readEvents(withPcm(pcm, p => x.tinyasr_session_push(s, p, pcm.length)));
  }
  if (op === 'finishSession') {
    const s = sessions.get(a.id);
    if (!s) throw new Error('Unknown or closed session');
    const out = readEvents(x.tinyasr_session_finish(s));
    sessions.delete(a.id);
    x.tinyasr_session_free(s);
    return out;
  }
  if (op === 'freeSession') {
    const s = sessions.get(a.id);
    if (s) { sessions.delete(a.id); x.tinyasr_session_free(s); }
    return null;
  }
  if (op === 'detect') {
    if (!pcm || pcm.length === 0) return 'null';
    const lang = x.tinyasr_alloc(32), prob = x.tinyasr_alloc(4);
    try {
      const rc = withStr(a.candidates, cand => withPcm(pcm, p =>
        x.tinylid_detect(L, p, pcm.length, cand, lang, 32, prob)));
      if (rc < 0) throw new Error('Language detection failed');
      if (rc === 0) return 'null';
      const p = new Float32Array(MEM.buffer, prob, 1)[0];
      return JSON.stringify({ code: str(lang), probability: p });
    } finally {
      x.tinyasr_dealloc(lang, 32);
      x.tinyasr_dealloc(prob, 4);
    }
  }
  if (op === 'dispose') {
    freeAll();
    return null;
  }
  throw new Error('Unknown op: ' + op);
}

let chain = Promise.resolve();
self.onmessage = e => {
  const m = e.data;
  chain = chain.then(async () => {
    try {
      const result = await run(m.op, JSON.parse(m.args || '{}'), m.files || [], m.pcm || null);
      self.postMessage({ id: m.id, result, error: null });
    } catch (err) {
      self.postMessage({ id: m.id, result: null, error: String(err && err.message || err) });
    }
  });
};
''';
