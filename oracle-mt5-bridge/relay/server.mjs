import http from 'node:http';
import crypto from 'node:crypto';
import { pathToFileURL } from 'node:url';

function timingSafeEqualStr(a, b) {
  const bufA = Buffer.from(String(a || ''), 'utf8');
  const bufB = Buffer.from(String(b || ''), 'utf8');
  if (bufA.length === 0 || bufA.length !== bufB.length) return false;
  return crypto.timingSafeEqual(bufA, bufB);
}

function isLoopbackAddress(addr) {
  const ip = String(addr || '');
  return ip === '127.0.0.1' || ip === '::1' || ip === '::ffff:127.0.0.1';
}

function setCorsHeaders(res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-Bridge-Secret');
  res.setHeader('Access-Control-Allow-Private-Network', 'true');
  res.setHeader('Cache-Control', 'no-store');
}

function sendJson(res, status, obj) {
  setCorsHeaders(res);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(obj));
}

function readJsonBody(req, maxBytes = 256 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', chunk => {
      total += chunk.length;
      if (total > maxBytes) {
        reject(new Error('Request body too large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8').trim();
      if (!raw) return resolve({});
      try {
        resolve(JSON.parse(raw));
      } catch {
        reject(new Error('Invalid JSON payload'));
      }
    });
    req.on('error', reject);
  });
}

function getProvidedSecret(req, urlObj, bodyObj) {
  const auth = String(req.headers['authorization'] || '');
  if (auth.toLowerCase().startsWith('bearer ')) return auth.slice(7).trim();
  const hdr = req.headers['x-bridge-secret'];
  if (hdr) return String(hdr).trim();
  if (bodyObj && typeof bodyObj.secret === 'string') return bodyObj.secret.trim();
  return String(urlObj.searchParams.get('secret') || '').trim();
}

export function createBridgeServer(options = {}) {
  const secret = String(options.secret ?? process.env.BRIDGE_SECRET ?? '').trim();
  if (!secret || secret.length < 12) {
    throw new Error('BRIDGE_SECRET must be set and at least 12 characters');
  }
  const allowRemoteEa = Boolean(options.allowRemoteEa || process.env.ALLOW_REMOTE_EA === '1');
  const maxLotGold = Number(options.maxLotGold ?? process.env.MAX_LOT_GOLD ?? 0.10);
  const maxLotBtc = Number(options.maxLotBtc ?? process.env.MAX_LOT_BTC ?? 0.20);
  const maxOpenPositions = Number(options.maxOpenPositions ?? process.env.MAX_OPEN_POSITIONS ?? 3);
  const cmdTtlMs = Number(options.cmdTtlMs ?? process.env.CMD_TTL_MS ?? 25000);
  const startMs = Date.now();

  let eaState = {
    updatedAt: 0,
    login: '',
    server: '',
    company: '',
    isDemo: true,
    balance: 0,
    equity: 0,
    freeMargin: 0,
    margin: 0,
    profit: 0,
    currency: 'USD',
    positions: [],
    closedDeals: [],
    quotes: {}
  };
  let pendingCommands = [];
  const recentAcks = [];

  function pruneExpiredCommands() {
    const now = Date.now();
    pendingCommands = pendingCommands.filter(c => c.expiresAt > now);
  }

  function validateClientCommand(body) {
    const action = String(body?.action || '').trim().toUpperCase();
    const allowed = ['BUY', 'SELL', 'CLOSE', 'PARTIAL_CLOSE', 'CLOSE_ALL', 'MODIFY_SLTP', 'PING'];
    if (!allowed.includes(action)) {
      return { error: `Unsupported action: ${action || 'EMPTY'}` };
    }
    const symbol = String(body?.symbol || '').trim().toUpperCase();
    const volume = Number(body?.volume || 0);
    const ticket = body?.ticket !== undefined ? Number(body.ticket) : 0;
    const sl = Number(body?.sl || 0);
    const tp = Number(body?.tp || 0);
    if (!Number.isFinite(sl) || sl < 0 || !Number.isFinite(tp) || tp < 0) {
      return { error: 'Invalid negative or non-finite SL/TP price' };
    }
    const comment = String(body?.comment || 'NeuroTrade').replace(/[^a-zA-Z0-9._ -]/g, '').slice(0, 24);

    if (action === 'BUY' || action === 'SELL') {
      if (!symbol) return { error: 'Missing symbol for market order' };
      const isBtc = symbol.includes('BTC');
      const maxLot = isBtc ? maxLotBtc : maxLotGold;
      if (!(volume >= 0.01) || volume > maxLot) {
        return { error: `Lot size ${volume} outside allowed [0.01 .. ${maxLot}]` };
      }
      const pendingOpenCount = pendingCommands.filter(c => c.action === 'BUY' || c.action === 'SELL').length;
      if (((eaState.positions || []).length + pendingOpenCount) >= maxOpenPositions) {
        return { error: `Max open MT5 positions (${maxOpenPositions}) reached` };
      }
    }
    if ((action === 'CLOSE' || action === 'PARTIAL_CLOSE' || action === 'MODIFY_SLTP') && !(ticket > 0)) {
      return { error: 'Valid positive MT5 position ticket required' };
    }
    if (action === 'PARTIAL_CLOSE' && !(volume >= 0.01)) {
      return { error: 'PARTIAL_CLOSE requires volume >= 0.01' };
    }

    const now = Date.now();
    return {
      cmd: {
        cmdId: 'NT-' + now.toString(36) + '-' + crypto.randomBytes(3).toString('hex'),
        action,
        symbol,
        volume: Number((volume || 0).toFixed(2)),
        ticket,
        sl: Number((sl || 0).toFixed(5)),
        tp: Number((tp || 0).toFixed(5)),
        comment,
        createdAt: now,
        expiresAt: now + cmdTtlMs
      }
    };
  }

  const server = http.createServer(async (req, res) => {
    setCorsHeaders(res);
    if (req.method === 'OPTIONS') {
      res.writeHead(204);
      res.end();
      return;
    }

    const urlObj = new URL(req.url || '/', 'http://localhost');
    const path = urlObj.pathname;
    const now = Date.now();
    const eaAgeMs = eaState.updatedAt > 0 ? (now - eaState.updatedAt) : -1;
    const eaOnline = eaState.updatedAt > 0 && eaAgeMs <= 10000;

    if (req.method === 'GET' && path === '/health') {
      sendJson(res, 200, {
        ok: true,
        uptimeSec: Math.floor((now - startMs) / 1000),
        eaOnline,
        eaAgeMs
      });
      return;
    }

    let body = {};
    if (req.method === 'POST') {
      try {
        body = await readJsonBody(req);
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
        return;
      }
    }

    const provided = getProvidedSecret(req, urlObj, body);
    if (!timingSafeEqualStr(provided, secret)) {
      sendJson(res, 401, { ok: false, error: 'Unauthorized bridge secret' });
      return;
    }

    if (path.startsWith('/ea/') && !allowRemoteEa && !isLoopbackAddress(req.socket?.remoteAddress)) {
      sendJson(res, 403, { ok: false, error: 'EA endpoints accept loopback connections only' });
      return;
    }

    if (req.method === 'GET' && path === '/api/state') {
      pruneExpiredCommands();
      sendJson(res, 200, {
        ok: true,
        eaOnline,
        eaAgeMs,
        ea: eaState,
        pendingCount: pendingCommands.length,
        recentAcks: recentAcks.slice(0, 15)
      });
      return;
    }

    if (req.method === 'POST' && path === '/api/command') {
      pruneExpiredCommands();
      const { cmd, error } = validateClientCommand(body);
      if (error) {
        sendJson(res, 400, { ok: false, error });
        return;
      }
      pendingCommands.push(cmd);
      sendJson(res, 200, { ok: true, eaOnline, cmd });
      return;
    }

    if (req.method === 'POST' && path === '/ea/poll') {
      if (body && typeof body === 'object') {
        eaState = {
          updatedAt: now,
          login: String(body.login || eaState.login || ''),
          server: String(body.server || eaState.server || ''),
          company: String(body.company || eaState.company || ''),
          isDemo: body.isDemo !== undefined ? Boolean(body.isDemo) : eaState.isDemo,
          balance: Number(body.balance ?? eaState.balance ?? 0),
          equity: Number(body.equity ?? eaState.equity ?? 0),
          freeMargin: Number(body.freeMargin ?? eaState.freeMargin ?? 0),
          margin: Number(body.margin ?? eaState.margin ?? 0),
          profit: Number(body.profit ?? eaState.profit ?? 0),
          currency: String(body.currency || eaState.currency || 'USD'),
          goldSym: String(body.goldSym || eaState.goldSym || ''),
          btcSym: String(body.btcSym || eaState.btcSym || ''),
          positions: Array.isArray(body.positions) ? body.positions : eaState.positions,
          closedDeals: Array.isArray(body.closedDeals) ? body.closedDeals.slice(0, 40) : eaState.closedDeals,
          quotes: (body.quotes && typeof body.quotes === 'object') ? body.quotes : eaState.quotes
        };
      }
      pruneExpiredCommands();
      const batch = pendingCommands.splice(0, 10);
      sendJson(res, 200, { ok: true, commands: batch });
      return;
    }

    if (req.method === 'POST' && path === '/ea/ack') {
      const ack = {
        cmdId: String(body.cmdId || ''),
        status: String(body.status || 'UNKNOWN'),
        ticket: Number(body.ticket || 0),
        fillPrice: Number(body.fillPrice || 0),
        message: String(body.message || ''),
        ts: now
      };
      if (ack.cmdId) {
        pendingCommands = pendingCommands.filter(c => c.cmdId !== ack.cmdId);
      }
      recentAcks.unshift(ack);
      if (recentAcks.length > 50) recentAcks.length = 50;
      sendJson(res, 200, { ok: true });
      return;
    }

    sendJson(res, 404, { ok: false, error: 'Route not found' });
  });

  return server;
}

if (import.meta.url === pathToFileURL(process.argv[1] || '').href) {
  const port = Number(process.env.PORT || 8787);
  const host = String(process.env.BIND_HOST || '0.0.0.0');
  const srv = createBridgeServer();
  srv.listen(port, host, () => {
    console.log(`NEUROTRADE MT5 Relay listening on http://${host}:${port}`);
  });
}
