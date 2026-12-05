const assert = require('node:assert/strict');
const fs = require('node:fs');
const { WASI } = require('node:wasi');

const modulePath = process.argv[2];
assert(modulePath, 'Pass the compiled fanqie source.wasm');
const moduleBytes = fs.readFileSync(modulePath);
const encode = (value) => Buffer.from(JSON.stringify(value));

function fixture(respond) {
  const requests = [];
  const storage = new Map([
    ['device_pool', encode({ android: [{
      device_id: '1000000000001', install_id: '1000000000002',
      secret_key: '00000000000000000000000000000000',
      platform: 'android', status: 'active', created_time: '', last_used: '',
      use_count: 0, cdid: '00000000-0000-4000-8000-000000000000',
    }] })],
  ]);
  const wasi = new WASI({ version: 'preview1' });
  let instance;
  let pending;
  const memory = () => Buffer.from(instance.exports.memory.buffer);
  instance = new WebAssembly.Instance(new WebAssembly.Module(moduleBytes), {
    wasi_snapshot_preview1: wasi.wasiImport,
    fq_novel_v1: {
      invoke(operation, pointer, length) {
        const input = memory().subarray(pointer, pointer + length);
        if (operation === 1) {
          pending = storage.get(input.toString());
          return pending?.length ?? -1;
        }
        if (operation === 2) {
          const split = input.indexOf(0);
          storage.set(input.subarray(0, split).toString(), Buffer.from(input.subarray(split + 1)));
          pending = Buffer.alloc(0);
          return 0;
        }
        assert.equal(operation, 0);
        const url = new URL(JSON.parse(input).url);
        requests.push(url);
        pending = encode({
          status: 200,
          headers: [],
          body: encode({ code: 0, data: respond(url) }).toString('base64'),
        });
        return pending.length;
      },
      receive(pointer, length) {
        assert.equal(pending.copy(memory(), pointer), length);
        return length;
      },
    },
  });
  wasi.initialize(instance);
  return {
    requests,
    home(channel, cursor) {
      const query = new URLSearchParams(cursor ? { cursor } : {});
      const input = encode({ path: `/v1/home/${channel}`, query: query.toString() });
      const { novel_alloc, novel_free, novel_request } = instance.exports;
      const pointer = novel_alloc(input.length);
      input.copy(memory(), pointer);
      const result = novel_request(pointer, input.length);
      novel_free(pointer, input.length);
      const start = Number(result >> 32n);
      const length = Number(result & 0xffffffffn);
      const frame = memory().subarray(start, start + length);
      const page = { status: frame.readInt32BE(), body: JSON.parse(frame.subarray(4)) };
      novel_free(start, length);
      return page;
    },
  };
}

const cases = [
  ['recommended', 2, 0, 385, 'book'],
  ['novels', 25, 0, 385, 'book'],
  ['dramas', 8, 12, 506, 'video'],
  ['animated', 24, 13, 385, 'manju'],
  ['comics', 9, 4, 187, 'manga'],
  ['audiobooks', 5, 12, 337, 'audio'],
];

for (const [channel, tab, template, showType, kind] of cases) {
  const card = (id) => ['video', 'manju'].includes(kind)
    ? { series_id: id, series_title: '剧集' }
    : { book_id: id, book_name: '作品' };
  const items = (id) => ['video', 'manju'].includes(kind)
    ? { video_data: [card(id)] }
    : { book_data: [card(id)] };
  const cell = {
    show_type: showType, cell_id_str: '1234',
    ...(tab === 8 ? { next_offset: 6, cell_data: [{ show_type: 339, ...items('11') }] } : items('11')),
  };
  const firstCell = tab === 25
    ? { show_type: 384, cell_id_str: '1234', cell_data: [
      { show_type: 385, next_offset: 12, book_data: [card('11')] },
    ] }
    : cell;
  const other = { tab_type: 16, title: '视频' };
  const source = fixture((url) => {
    const q = url.searchParams;
    assert.equal(q.get('tab_type'), String(tab));
    if (url.pathname.endsWith('/bookmall/tab/v')) {
      const next = q.get('offset') !== '0';
      if (next) {
        assert.equal(q.get('tab_index'), '1');
        assert.equal(q.get('offset'), '5');
        assert.equal(q.get('session_id'), 'channel-session');
        assert.equal(q.get('client_req_type'), '2');
      }
      return {
        tab_index: 1,
        tab_item: [other, {
          tab_type: tab, client_template: template, session_id: 'channel-session',
          has_more: tab === 2 && !next,
          next_offset: tab === 2 && !next ? 5 : 1,
          ...(next ? {} : { bottom_unlimited: true }),
          cell_data: next ? [{ show_type: 339, book_data: [card('12')] }] : [firstCell],
        }],
      };
    }
    assert(url.pathname.endsWith('/bookmall/cell/change/v'), url.pathname);
    assert.equal(q.get('cell_id'), '1234');
    assert.equal(q.get('client_template'), String(template));
    assert.equal(q.get('change_type'), '0');
    assert.equal(q.get('client_req_type'), '2');
    const continued = q.get('session_id') === 'cell-session';
    assert.equal(q.get('session_id'), continued ? 'cell-session' : 'channel-session');
    assert.equal(q.get('offset'), continued ? '20' : tab === 25 ? '12' : tab === 8 ? '6' : '0');
    return {
      cell_view: { show_type: showType, ...items(continued ? '14' : '13') },
      session_id: 'cell-session', next_offset: continued ? 30 : 20, has_more: !continued,
    };
  });
  const first = source.home(channel);
  assert.equal(first.status, 200);
  assert.equal(first.body.items[0].kind ?? 'book', kind);
  assert(first.body.nextCursor, channel);
  const channelPage = tab === 2 ? source.home(channel, first.body.nextCursor) : first;
  assert.equal(channelPage.status, 200);
  const cellFirst = source.home(channel, channelPage.body.nextCursor);
  assert.equal(cellFirst.status, 200);
  assert.equal(cellFirst.body.items[0].id ?? cellFirst.body.items[0].bookId, '13');
  const last = source.home(channel, cellFirst.body.nextCursor);
  assert.equal(last.status, 200);
  assert.equal(last.body.items[0].id ?? last.body.items[0].bookId, '14');
  assert.equal(last.body.nextCursor, null);
  assert.equal(source.requests.length, tab === 2 ? 4 : 3);
}

const moved = fixture((url) => ({
  tab_index: url.searchParams.get('tab_index') === '2' ? 2 : 0,
  tab_item: [{ tab_type: 2 }, { tab_type: 5 }, {
    tab_type: 9, ...(url.searchParams.get('tab_index') === '2' ? {
      cell_data: [{ manga_id: '15', title: '漫画' }], bottom_unlimited: false,
    } : {}),
  }],
}));
const resolved = moved.home('comics');
assert.equal(resolved.status, 200);
assert.equal(resolved.body.items[0].id, '15');
assert.equal(resolved.body.nextCursor, null);
assert.deepEqual(moved.requests.map((url) => url.searchParams.get('tab_index')), ['0', '2']);

const missing = fixture(() => ({ tab_index: 0, tab_item: [{ tab_type: 2, cell_data: [] }] }));
assert.equal(missing.home('comics').status, 502);
assert.equal(missing.requests.length, 1);
console.log('Six official home feeds, terminal cursors, and relocated tabs passed.');
