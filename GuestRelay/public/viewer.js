(function showWindow() {
  "use strict";

  const byId = id => document.getElementById(id);
  const canvas = byId("window");
  const output = canvas.getContext("2d", { alpha: false });
  const utf8 = s => new TextEncoder().encode(s);
  const join = (...parts) => {
    const result = new Uint8Array(parts.reduce((n, part) => n + part.length, 0));
    let index = 0;
    for (const part of parts) {
      result.set(part, index);
      index += part.length;
    }
    return result;
  };
  const encoded = bytes => btoa(String.fromCharCode(...bytes)).replaceAll("/", "_").replaceAll("+", "-").replace(/=+$/, "");
  const decoded = text => Uint8Array.from(atob(text.replaceAll("_", "/").replaceAll("-", "+")), c => c.charCodeAt(0));

  let socket, pendingSecret, keys, timeout, feedbackTimeout;
  let closed = false, canClick = false, paused = false, shown = null;
  let expires = Infinity, uninterruptedUntil = Infinity, lastRecord;
  let outbound = Promise.resolve(), inbound = Promise.resolve();
  let queued = 0, buffered = 0;
  const events = new AbortController();

  function finish(title, detail = "") {
    if (closed) return;
    closed = true;
    events.abort();
    clearTimeout(timeout);
    clearTimeout(feedbackTimeout);
    pendingSecret?.fill(0);
    keys = pendingSecret = null;
    canClick = false;
    shown = null;
    socket?.close();
    output?.clearRect(0, 0, canvas.width, canvas.height);
    if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
    byId("expand").title = "Full Screen";
    byId("expand").setAttribute("aria-label", "Full Screen");
    canvas.width = canvas.height = 1;
    canvas.hidden = byId("leave").hidden = byId("session").hidden = byId("expand").hidden = byId("feedback").hidden = true;
    byId("compare").hidePopover?.();
    byId("digits").textContent = "";
    byId("code").setAttribute("aria-label", "Connection code");
    byId("status").textContent = title;
    byId("detail").textContent = detail;
    byId("notice").hidden = false;
  }

  function interrupted() {
    if (keys && lastRecord) finish("Sharing ended", "Open the link again if it’s still active.");
    else finish("Window unavailable", "The link may have expired or someone may already be viewing it.");
  }

  // WebSocket close events and JS timers can both be delayed by sleep or a frozen tab.
  // Clear a stale picture on resume, even if a relay leaves the connection open.
  function checkDeadline() {
    if (closed) return;
    const remaining = Math.min(expires - Date.now(), uninterruptedUntil - performance.now(),
      lastRecord + 25000 - Date.now());
    if (remaining <= 0) return interrupted();
    clearTimeout(timeout);
    timeout = setTimeout(checkDeadline, remaining);
  }

  function feedback() {
    byId("feedback").textContent = "That control isn’t available.";
    byId("feedback").hidden = false;
    clearTimeout(feedbackTimeout);
    feedbackTimeout = setTimeout(() => { byId("feedback").hidden = true; }, 2200);
  }

  // Fresh P-256 keys for every browser, authenticated by the link. Both public keys are
  // bound to every derived value. The first sealed record authenticates the Mac to us.
  async function handshake(remote) {
    if (!pendingSecret || remote.length !== 65 || remote[0] !== 4) throw Error();
    const secret = pendingSecret;
    const subtle = crypto.subtle;
    const curve = { name: "ECDH", namedCurve: "P-256" };
    const mac = await subtle.importKey("raw", remote, curve, false, []);
    const pair = await subtle.generateKey(curve, false, ["deriveBits"]);
    const local = new Uint8Array(await subtle.exportKey("raw", pair.publicKey));
    const transcript = label => join(utf8("Casement guest v1 " + label), remote, local);
    const signer = await subtle.importKey("raw", secret, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    const proof = new Uint8Array(await subtle.sign("HMAC", signer, transcript("proof")));
    const shared = await subtle.deriveBits({ name: "ECDH", public: mac }, pair.privateKey, 256);
    const base = await subtle.importKey("raw", shared, "HKDF", false, ["deriveKey", "deriveBits"]);
    new Uint8Array(shared).fill(0);
    const params = label => ({ name: "HKDF", hash: "SHA-256", salt: secret, info: transcript(label) });
    const aes = (label, usage) => subtle.deriveKey(params(label), base, { name: "AES-GCM", length: 256 }, false, [usage]);
    const [send, receive, check] = await Promise.all([
      aes("viewer", "encrypt"), aes("host", "decrypt"), subtle.deriveBits(params("code"), base, 32)
    ]);
    secret.fill(0);
    pendingSecret = null;
    if (closed) return;
    const code = String(new DataView(check).getUint32(0) % 1000000).padStart(6, "0");
    keys = { send, receive, code, sent: 0, read: 0 };
    socket.send(join(local, proof));
  }

  function params(sequence) {
    if (sequence >= 2 ** 32) throw Error();
    const iv = new Uint8Array(12);
    new DataView(iv.buffer).setUint32(8, sequence);
    return { name: "AES-GCM", iv };
  }

  function send(plain) {
    if (closed || !keys) return;
    if (++queued > 8) return interrupted();
    outbound = outbound.then(async () => {
      if (closed) return;
      const record = await crypto.subtle.encrypt(params(keys.sent++), keys.send, plain);
      if (!closed) socket.send(record);
      queued--;
    }).catch(interrupted);
  }

  async function receive(data) {
    if (closed) return;
    if (!keys) return handshake(new Uint8Array(data));
    const plain = new Uint8Array(await crypto.subtle.decrypt(params(keys.read++), keys.receive, data));
    if (closed) return;
    if (expires === Infinity && plain[0] !== 2) throw Error();
    if (lastRecord && Date.now() - lastRecord >= 25000) return interrupted();
    lastRecord = Date.now();
    switch (plain[0]) {
      case 1: { // Frame id and one bounded JPEG, acknowledged only after display.
        if (paused || plain.length <= 5) throw Error();
        const picture = await createImageBitmap(new Blob([plain.subarray(5)], { type: "image/jpeg" }));
        try {
          if (closed) return;
          if (picture.width > 2048 || picture.height > 2048) throw Error();
          if (canvas.width !== picture.width) canvas.width = picture.width;
          if (canvas.height !== picture.height) canvas.height = picture.height;
          output.drawImage(picture, 0, 0);
        } finally { picture.close(); }
        shown = plain.slice(1, 5);
        byId("notice").hidden = true;
        canvas.hidden = byId("session").hidden = false;
        byId("expand").hidden = !document.fullscreenEnabled;
        checkDeadline();
        send(join(Uint8Array.of(16), shown));
        break;
      }
      case 2:
        if (plain.length !== 7 || plain[1] > 1 || plain[2] > 1) throw Error();
        const remaining = new DataView(plain.buffer).getUint32(3);
        if (!remaining || remaining > 604800000) throw Error();
        expires = Math.min(expires, Date.now() + remaining);
        uninterruptedUntil = Math.min(uninterruptedUntil, performance.now() + remaining);
        canClick = plain[1] === 1;
        byId("digits").textContent = keys.code.slice(0, 3) + " " + keys.code.slice(3);
        byId("code").setAttribute("aria-label", "Connection code " + keys.code.split("").join(" "));
        if (paused !== (plain[2] === 1)) {
          paused = plain[2] === 1;
          shown = null;
          canvas.width = canvas.height = 1;
          canvas.hidden = byId("expand").hidden = byId("feedback").hidden = true;
          byId("notice").hidden = byId("session").hidden = false;
          byId("status").textContent = paused ? "Window paused" : "Opening window…";
          byId("detail").textContent = paused ? "The person sharing can bring the window forward on their Mac." : "";
          checkDeadline();
        }
        byId("mode").textContent = canClick ? "Clicks Allowed" : "View Only";
        byId("mode").classList.toggle("enabled", canClick);
        canvas.classList.toggle("enabled", canClick);
        break;
      case 3:
        if (plain.length !== 1) throw Error();
        feedback();
        break;
      case 4:
        if (plain.length !== 1) throw Error();
        if (shown || paused) checkDeadline();
        send(Uint8Array.of(17));
        break;
      default: throw Error();
    }
  }

  async function open() {
    const part = location.hash.slice(1);
    history.replaceState(null, "", "/");
    if (!/^v1\.[A-Za-z0-9_-]{43}$/.test(part)) {
      return finish("Open a shared window", "Use the complete link from the person sharing their window.");
    }
    if (!globalThis.crypto?.subtle || !globalThis.WebSocket || !globalThis.createImageBitmap || !output) {
      return finish("Update your browser", "Open the HTTPS link in a current version of Safari, Edge, Chrome or Firefox with secure WebSockets enabled.");
    }
    const text = part.slice(3);
    pendingSecret = decoded(text);
    if (encoded(pendingSecret) !== text) throw Error();
    byId("status").textContent = "Opening window…";
    byId("detail").textContent = "";
    const room = encoded(new Uint8Array(await crypto.subtle.digest("SHA-256", pendingSecret)));
    if (closed) return;
    socket = new WebSocket((location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/watch");
    socket.binaryType = "arraybuffer";
    byId("leave").hidden = false;
    timeout = setTimeout(interrupted, 18000);
    socket.onopen = () => socket.send(room);
    socket.onclose = socket.onerror = interrupted;
    socket.onmessage = event => {
      const data = event.data;
      if (!(data instanceof ArrayBuffer) || data.byteLength > 2097152 || ++buffered > 6) return interrupted();
      inbound = inbound.then(() => receive(data)).then(() => buffered--).catch(interrupted);
    };
  }

  canvas.addEventListener("click", event => {
    if (shown) checkDeadline();
    if (!canClick || !shown || closed) return;
    const rect = canvas.getBoundingClientRect();
    const x = (event.clientX - rect.left) / rect.width;
    const y = (event.clientY - rect.top) / rect.height;
    if (!(x >= 0 && x <= 1 && y >= 0 && y <= 1)) return;
    const click = new Uint8Array(9);
    click[0] = 32;
    click.set(shown, 1);
    const view = new DataView(click.buffer);
    view.setUint16(5, Math.round(x * 65535));
    view.setUint16(7, Math.round(y * 65535));
    send(click);
  }, { signal: events.signal });
  byId("expand").onclick = async () => {
    try {
      if (document.fullscreenElement) await document.exitFullscreen();
      else await document.documentElement.requestFullscreen();
    } catch { byId("expand").hidden = true; }
  };
  document.addEventListener("fullscreenchange", () => {
    const title = document.fullscreenElement ? "Exit Full Screen" : "Full Screen";
    byId("expand").title = title;
    byId("expand").setAttribute("aria-label", title);
  }, { signal: events.signal });
  byId("leave").onclick = () => finish("You left the window");
  document.addEventListener("visibilitychange", () => { if (shown || paused) checkDeadline(); }, { signal: events.signal });
  window.addEventListener("pagehide", () => finish("Sharing ended"), { signal: events.signal });
  // A second invitation in a tab already on this origin may change only the
  // fragment. End the old connection and give the new one its own keys and timers.
  window.onhashchange = () => {
    if (!location.hash) return;
    finish("Opening window…");
    showWindow();
  };
  open().catch(interrupted);
})();
