// view's page against a made-up server: run by scripts/page-check.sh. Each check opens the page anew, with a
// WebSocket that records what the page sends and lets a check say what the server sends, a VideoDecoder that
// records what it is given, and Playwright's clock. Checks look at what is sent and at the page's state, and at
// its wording only to tell one note from another. With a name (or part of one) as the argument, only those checks run.
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { chromium } = require("playwright");

const PAGE = fs.readFileSync(path.join(__dirname, "../Rust/roamrunctl/src/view.html"), "utf8");
const URL = "http://localhost:8099/";

// In the page before its script: the fakes, and what a check uses to play the server.
const FAKES = () => {
  window.__sockets = [];
  class FakeSocket {
    constructor(url) {
      this.url = url; this.readyState = 0; this.sent = [];
      window.__sockets.push(this);
      setTimeout(() => { if (this.readyState === 0) { this.readyState = 1; this.onopen && this.onopen(); } }, 0);
    }
    send(data) { this.sent.push(data); }
    close() { this.readyState = 3; }
  }
  Object.assign(FakeSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 });
  window.WebSocket = FakeSocket;
  window.__decoders = [];
  class FakeDecoder {
    constructor({ output, error }) { this.output = output; this.error = error; this.state = "unconfigured"; this.decoded = []; window.__decoders.push(this); }
    configure(config) { this.state = "configured"; this.config = config; }
    decode(chunk) { this.decoded.push({ type: chunk.type, timestamp: chunk.timestamp }); }
    close() { this.state = "closed"; }
    static isConfigSupported() { return Promise.resolve({ supported: true }); }
  }
  window.VideoDecoder = FakeDecoder;
  window.EncodedVideoChunk = class { constructor(init) { Object.assign(this, init); } };
  const socket = (i) => window.__sockets[i ?? window.__sockets.length - 1];
  window.__says = (message, i) => socket(i).onmessage({ data: JSON.stringify(message) });
  // A frame as view sends it: a flag (1: key), the server's ms (8 bytes), the access unit.
  window.__frame = (key, ms, i) => {
    const data = new ArrayBuffer(9 + 4), view = new DataView(data);
    view.setUint8(0, key ? 1 : 0);
    view.setBigUint64(1, BigInt(ms));
    // As a browser gives it: a Blob unless the page asked for ArrayBuffers.
    const s = socket(i);
    s.onmessage({ data: s.binaryType === "arraybuffer" ? data : new Blob([data]) });
  };
  window.__closes = (code, i) => { const s = socket(i); s.readyState = 3; s.onclose && s.onclose({ code }); };
  window.__sent = (i) => socket(i).sent.map((m) => JSON.parse(m));
  // The decoder's picture for the chunk with this timestamp (µs).
  window.__decoded = (timestamp) => {
    const frame = document.createElement("canvas");
    Object.assign(frame, { width: 10, height: 10, timestamp, displayWidth: 10, displayHeight: 10, close() {} });
    window.__decoders[window.__decoders.length - 1].output(frame);
  };
};

const PICTURE = { type: "picture", codec: "hvc1.1.6.L120.90", width: 400, height: 800, crop: [390, 844] };
// The server's hello and picture, and a key frame decoded: the device's screen shown, on the socket given (the last).
const shown = (page, i) => page.evaluate(([picture, i]) => { __says({ type: "hello" }, i); __says(picture, i); __frame(true, 20, i); __decoded(20000); }, [PICTURE, i]);

const checks = {
  async "says hello with no token, then decodes from a key frame on and acknowledges each frame"(page) {
    assert.deepEqual(await page.evaluate(() => __sent()), [{ type: "hello", token: "" }]);
    await page.evaluate((picture) => { __says({ type: "hello", feedback: true, sound: true }); __says(picture); __frame(false, 10); __frame(true, 20); __frame(false, 30); }, PICTURE);
    const decoder = await page.evaluate(() => ({ config: __decoders.at(-1).config, decoded: __decoders.at(-1).decoded }));
    assert.equal(decoder.config.codec, PICTURE.codec);
    assert.deepEqual(decoder.decoded, [{ type: "key", timestamp: 20000 }, { type: "delta", timestamp: 30000 }]);
    // The delta before the key frame is acknowledged at once; a decoded one once it is.
    assert.deepEqual(await page.evaluate(() => __sent().filter((m) => m.type === "ack")), [{ type: "ack", t: 10 }]);
    await page.evaluate(() => __decoded(20000));
    assert.deepEqual(await page.evaluate(() => __sent().filter((m) => m.type === "ack").map((m) => m.t)), [10, 20]);
    assert.match(await page.getAttribute("#state", "class"), /\blive\b/);
  },

  async "connects again when the server says nothing for 5 s, and not while it speaks each second"(page) {
    for (let i = 0; i < 10; i++) { await page.evaluate(() => __says({ type: "counts" })); await page.clock.runFor(1000); }
    assert.equal(await page.evaluate(() => __sockets.length), 1);
    await page.clock.runFor(7000);
    assert.equal(await page.evaluate(() => __sockets.length), 2);
    assert.equal(await page.evaluate(() => __sockets[0].readyState), 3);
  },

  async "asks for the token when one is needed, keeps it for the session, and forgets one refused"(page) {
    await page.evaluate(() => __closes(1008));
    assert.equal(await page.isVisible("#ask"), true);
    await page.clock.runFor(20000);
    assert.equal(await page.evaluate(() => __sockets.length), 1);
    await page.fill("#tokenInput", "abc");
    await page.press("#tokenInput", "Enter");
    await page.clock.runFor(10);
    assert.deepEqual(await page.evaluate(() => __sent()), [{ type: "hello", token: "abc" }]);
    assert.equal(await page.evaluate(() => sessionStorage.getItem("roamrunctl-token")), "abc");
    await page.evaluate(() => __closes(1008));
    assert.equal(await page.isVisible("#ask"), true);
    assert.equal(await page.inputValue("#tokenInput"), "");
    assert.equal(await page.evaluate(() => sessionStorage.getItem("roamrunctl-token")), null);
  },

  async "gives up with a reason when the decoder fails before any picture, and connects no more"(page) {
    await page.evaluate((picture) => { __says({ type: "hello" }); __says(picture); for (let i = 0; i < 3; i++) __decoders.at(-1).error(new Error("bad")); }, PICTURE);
    assert.match(await page.getAttribute("#state", "class"), /\bdown\b/);
    assert.equal(await page.isVisible("#veil"), true);
    await page.clock.runFor(30000);
    assert.equal(await page.evaluate(() => __sockets.length), 1);
    assert.equal(await page.evaluate(() => __sockets[0].readyState), 3);
  },

  async "asks for a key frame when the decoder fails after a picture"(page) {
    await page.evaluate((picture) => { __says({ type: "hello" }); __says(picture); __frame(true, 20); __decoded(20000); __decoders.at(-1).error(new Error("bad")); }, PICTURE);
    assert.ok((await page.evaluate(() => __sent())).some((m) => m.type === "keyframe"));
    assert.equal(await page.evaluate(() => __sockets.length), 1);
  },

  async "a click taps, a press held taps long, a drag swipes, all in the device's terms"(page) {
    await shown(page);
    const box = await page.locator("#screen").boundingBox();
    const at = (x, y) => [box.x + x * box.width, box.y + y * box.height];
    await page.mouse.move(...at(0.5, 0.25)); await page.mouse.down(); await page.mouse.up();
    await page.mouse.move(...at(0.25, 0.5)); await page.mouse.down(); await page.clock.runFor(800); await page.mouse.up();
    await page.mouse.move(...at(0.5, 0.75)); await page.mouse.down(); await page.mouse.move(...at(0.5, 0.25), { steps: 5 }); await page.clock.runFor(300); await page.mouse.up();
    const inputs = (await page.evaluate(() => __sent())).filter((m) => ["tap", "swipe"].includes(m.type));
    assert.equal(inputs.length, 3, JSON.stringify(inputs));
    const near = (a, b) => Math.abs(a - b) < 0.02;
    assert.ok(inputs[0].type === "tap" && near(inputs[0].x, 0.5) && near(inputs[0].y, 0.25), JSON.stringify(inputs[0]));
    assert.ok(inputs[1].type === "swipe" && near(inputs[1].x1, inputs[1].x2) && near(inputs[1].y1, inputs[1].y2) && inputs[1].ms >= 500, JSON.stringify(inputs[1]));
    assert.ok(inputs[2].type === "swipe" && near(inputs[2].y1, 0.75) && near(inputs[2].y2, 0.25), JSON.stringify(inputs[2]));
  },

  async "keys outside a US keyboard go as one paste, before an input that follows"(page) {
    await shown(page);
    await page.evaluate(() => { for (const key of ["ä", "é"]) document.body.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true })); });
    await page.locator("#screen").click();
    const inputs = (await page.evaluate(() => __sent())).filter((m) => !["hello", "ack"].includes(m.type));
    assert.deepEqual(inputs.slice(0, 2).map((m) => [m.type, m.text]), [["paste", "äé"], ["tap", undefined]]);
  },

  async "characters made with Option (a Mac) or AltGr go to the device, and the browser's shortcuts don't"(page) {
    const typedWith = (keys) => page.evaluate((keys) => {
      const before = __sent().length;
      for (const init of keys) document.body.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init }));
      flushUnusual();
      return __sent().slice(before).map((m) => [m.type, m.text]);
    }, keys);
    await page.addInitScript(() => Object.defineProperty(navigator, "platform", { get: () => sessionStorage.getItem("platform") }));
    const at = async (platform) => {
      await page.evaluate((platform) => sessionStorage.setItem("platform", platform), platform);
      await page.reload();
      await page.waitForFunction(() => __sent().some((m) => m.type === "hello"));
    };
    await at("MacIntel");
    assert.deepEqual(await typedWith([
      { key: "@", altKey: true }, { key: "ß", altKey: true },
      { key: "Backspace", altKey: true }, { key: "ArrowLeft", altKey: true }, { key: "Dead", altKey: true },
      { key: "ƒ", altKey: true, ctrlKey: true }, { key: "c", metaKey: true }, { key: "å", metaKey: true, altKey: true }, { key: "a", ctrlKey: true },
    ]), [["type", "@"], ["paste", "ß"]]);
    assert.deepEqual(await typedWith([{ key: "\u00a0", altKey: true }]), [["type", " "]]);   // Option-Space
    await at("Win32");
    assert.deepEqual(await typedWith([
      { key: "@", altKey: true, ctrlKey: true, modifierAltGraph: true }, { key: "€", modifierAltGraph: true },
      { key: "AltGraph", ctrlKey: true, altKey: true, modifierAltGraph: true }, { key: "Enter", modifierAltGraph: true },
      { key: "t", ctrlKey: true, altKey: true, modifierAltGraph: true },
      { key: "Backspace", ctrlKey: true, altKey: true, modifierAltGraph: true }, { key: "Alt", ctrlKey: true, altKey: true, modifierAltGraph: true },
      { key: "f", altKey: true }, { key: "a", ctrlKey: true }, { key: "q", ctrlKey: true, altKey: true },
      { key: "[", ctrlKey: true, modifierAltGraph: true }, { key: "[", altKey: true, modifierAltGraph: true },
    ]), [["type", "@"], ["paste", "€"], ["type", "\n"]]);
    assert.match(await page.textContent("#toast"), /^Pasting/);   // none of AltGr itself
  },

  async "text pasted into Type keeps its line breaks, and what is too long to type is pasted, or said to be too long"(page) {
    await page.click("#keyboard");
    const paste = (text) => page.evaluate((text) => {
      const clipboardData = new DataTransfer();
      clipboardData.setData("text/plain", text);
      const taken = !$("typing").dispatchEvent(new ClipboardEvent("paste", { clipboardData, bubbles: true, cancelable: true }));
      if (!taken) document.execCommand("insertText", false, text);   // what the browser does with it then
    }, text);
    await page.press("#typing", "ArrowLeft");     // before the field's space: a paste leaves it ready for a Backspace
    await paste("one\r\ntwo\n");
    await page.keyboard.press("Backspace");
    await paste("one line\n");                     // a line copied with its break: typed, without it
    await paste("one\n\n");                       // an empty line after it: both breaks are kept
    await paste("a".repeat(2000));
    await paste("a".repeat(2001));
    const room = 65536 - JSON.stringify({ type: "paste", text: "" }).length;
    await paste("a\n" + "b".repeat(room - 3));     // the break takes two
    assert.match(await page.textContent("#toast"), /^Pasting/);
    await paste("a\n" + "b".repeat(room - 2));
    await page.evaluate(() => __says({ type: "done", what: "paste" }));   // the one before it, done meanwhile
    assert.equal(await page.isVisible("#toast"), true);
    assert.match(await page.textContent("#toast"), /^Too long to paste at once/);
    const inputs = (await page.evaluate(() => __sent())).filter((m) => ["type", "paste"].includes(m.type));
    assert.deepEqual(inputs.map((m) => [m.type, m.text.length]), [["paste", 8], ["type", 1], ["type", 8], ["paste", 5], ["type", 2000], ["paste", 2001], ["paste", room - 1]]);
    assert.equal(inputs[0].text, "one\ntwo\n");
    assert.equal(await page.inputValue("#typing"), " ");
  },

  async "no point is sent before this connection's first picture: after a reconnect the older one is shown"(page) {
    await shown(page);
    await page.evaluate(() => __closes(1006));
    await page.clock.runFor(2000);
    assert.equal(await page.evaluate(() => __sockets.length), 2);
    await page.locator("#screen").click({ force: true });
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => m.type !== "hello"), []);
    await shown(page);
    await page.locator("#screen").click();
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => m.type !== "hello" && m.type !== "ack").map((m) => m.type), ["tap"]);
  },

  async "after a reconnect, a frame the last connection's decoder still gives doesn't count as the screen now"(page) {
    await shown(page);
    await page.evaluate(() => __frame(true, 30));   // given to the decoder, not yet decoded
    await page.evaluate(() => __closes(1006));
    await page.clock.runFor(2000);
    await page.evaluate(() => __decoded(30000));
    await page.locator("#screen").click({ force: true });
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => m.type !== "hello"), []);
  },

  async "while the stream starts again, no point is sent until a frame of it is decoded"(page) {
    await shown(page);
    await page.evaluate(() => __says({ type: "status", text: "the stream stopped (no frames for 8 s): starting it again" }));
    await page.locator("#screen").click({ force: true });
    const points = async () => (await page.evaluate(() => __sent())).filter((m) => m.type === "tap").length;
    assert.equal(await points(), 0);
    await page.evaluate(() => { __frame(true, 40); __decoded(40000); });
    await page.locator("#screen").click();
    assert.equal(await points(), 1);
  },

  async "a frame given before the stream started again, or a press begun meanwhile, sends no point"(page) {
    await shown(page);
    const box = await page.locator("#screen").boundingBox();
    await page.evaluate(() => { __frame(true, 30); window.__before = __decoders.at(-1); });   // given, not yet decoded
    await page.evaluate(() => __says({ type: "status", text: "the stream stopped (no frames for 8 s): starting it again" }));
    await page.evaluate(() => __before.output(Object.assign(document.createElement("canvas"), { width: 10, height: 10, timestamp: 30000, displayWidth: 10, displayHeight: 10, close() {} })));
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.down();
    await page.evaluate(() => { __frame(true, 40); __decoded(40000); });   // the started stream's first frame
    await page.mouse.up();
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => ["tap", "swipe", "pinch"].includes(m.type)), []);
    await page.locator("#screen").click();
    assert.equal((await page.evaluate(() => __sent())).filter((m) => m.type === "tap").length, 1);
  },

  async "a press begun on a picture that went sends nothing when it lifts"(page) {
    await shown(page);
    const box = await page.locator("#screen").boundingBox();
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.down();
    await page.evaluate(() => __closes(1006));
    await page.clock.runFor(2000);
    await shown(page);
    await page.mouse.up();
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => ["tap", "swipe", "pinch"].includes(m.type)), []);
  },

  async "Type: a composition goes once chosen, and the Return that chooses it isn't sent"(page) {
    await page.click("#keyboard");
    await page.evaluate(() => {
      const typing = document.getElementById("typing");
      const key = (init) => typing.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true, ...init }));
      typing.dispatchEvent(new CompositionEvent("compositionstart"));
      typing.value = " 日本";
      key({ isComposing: true, keyCode: 229 });                 // Chrome: during the composition
      typing.dispatchEvent(new CompositionEvent("compositionend"));
      key({ isComposing: false, keyCode: 229 });                // Safari: after compositionend
      key({ keyCode: 13 });                                     // a Return of its own
    });
    const inputs = (await page.evaluate(() => __sent())).filter((m) => m.type !== "hello");
    assert.deepEqual(inputs.map((m) => [m.type, m.text]), [["paste", "日本"], ["type", "\n"]]);
  },

  async "what the server says of the device shows: inputs that failed, no sound, an agent's tap, the device gone"(page) {
    await page.evaluate((picture) => { __says({ type: "hello", sound: "decoded on macOS only" }); __says(picture); }, PICTURE);
    assert.equal(await page.isDisabled("#sound"), true);
    await page.evaluate(() => __says({ type: "error", what: "tap", error: "the device didn't take it" }));
    assert.equal(await page.isVisible("#toast"), true);
    await page.evaluate(() => __says({ type: "agent", what: "tap", points: [[0.5, 0.5]] }));
    assert.equal(await page.locator(".press").count(), 1);
    await page.evaluate(() => __says({ type: "status", text: "the connection to the device is gone (x): start view again, with the device connected" }));
    assert.match(await page.getAttribute("#state", "class"), /\bdown\b/);
  },

  async "a right click, a Control-click or a pen's side button sends nothing to the device, and opens no menu over the picture"(page) {
    await shown(page);
    await page.locator("#screen").click({ button: "right" });
    await page.locator("#screen").click({ modifiers: ["Control"] });
    await page.evaluate(() => {
      const pen = { pointerId: 7, pointerType: "pen", button: 2, buttons: 2, clientX: 100, clientY: 100, bubbles: true, cancelable: true };
      $("screen").dispatchEvent(new PointerEvent("pointerdown", pen));
      $("screen").dispatchEvent(new PointerEvent("pointerup", { ...pen, buttons: 0 }));
    });
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => ["tap", "swipe", "pinch"].includes(m.type)), []);
    assert.equal(await page.evaluate(() => $("screen").dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }))), false);
  },

  async "a press begun before the interface turns sends nothing when it lifts"(page) {
    await shown(page);
    const box = await page.locator("#screen").boundingBox();
    await page.mouse.move(box.x + box.width * 0.25, box.y + box.height * 0.5);
    await page.mouse.down();
    await page.evaluate(() => __says({ type: "counts", way: 3 }));
    await page.mouse.up();
    assert.deepEqual((await page.evaluate(() => __sent())).filter((m) => ["tap", "swipe", "pinch"].includes(m.type)), []);
  },

  async "Type: what replaces the field's whole text (select all) goes whole, typed, inserted (as a paste is) or composed"(page) {
    await page.click("#keyboard");
    await page.press("#typing", "ControlOrMeta+a");
    await page.keyboard.type("hi");
    await page.press("#typing", "ControlOrMeta+a");
    await page.keyboard.insertText("world");
    await page.press("#typing", "ControlOrMeta+a");
    const ime = await page.context().newCDPSession(page);
    await ime.send("Input.imeSetComposition", { text: "にほん", selectionStart: 3, selectionEnd: 3 });
    await ime.send("Input.insertText", { text: "日本" });
    // A space that replaces it goes too; text typed with the caret before the field's space goes without that space.
    await page.press("#typing", "ControlOrMeta+a");
    await page.keyboard.type(" ");
    await page.press("#typing", "ControlOrMeta+a");
    await page.keyboard.insertText(" ok");
    await page.press("#typing", "ArrowLeft");
    await page.keyboard.type("a");
    // Backspace goes, also as an input alone; a composition given up after Select All (the field emptied) sends nothing.
    await page.keyboard.press("Backspace");
    await page.evaluate(() => document.execCommand("delete"));
    // Delete with the caret before the field's space empties it too, and is no Backspace.
    await page.press("#typing", "Home");
    await page.keyboard.press("Delete");
    await page.press("#typing", "ControlOrMeta+a");
    await ime.send("Input.imeSetComposition", { text: "に", selectionStart: 1, selectionEnd: 1 });
    // A deletion in the composition that says it isn't composing (as Chrome may) is the composition's.
    await page.evaluate(() => document.getElementById("typing").dispatchEvent(new InputEvent("input", { inputType: "deleteContentBackward", isComposing: false, bubbles: true })));
    await ime.send("Input.imeSetComposition", { text: "", selectionStart: 0, selectionEnd: 0 });
    await page.evaluate(() => document.getElementById("typing").dispatchEvent(new CompositionEvent("compositionend")));
    // A replacement of another range than the caret's (iOS's double space, ". "): the field around it isn't kept.
    await page.evaluate(() => {
      const typing = document.getElementById("typing");
      typing.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertReplacementText", bubbles: true, cancelable: true }));
      typing.value = ". ";
      typing.dispatchEvent(new InputEvent("input", { inputType: "insertReplacementText", bubbles: true }));
    });
    const inputs = (await page.evaluate(() => __sent())).filter((m) => ["type", "paste"].includes(m.type));
    assert.deepEqual(inputs.map((m) => [m.type, m.text]), [["type", "h"], ["type", "i"], ["type", "world"], ["paste", "日本"], ["type", " "], ["type", " ok"], ["type", "a"], ["type", "\b"], ["type", "\b"], ["type", ". "]]);
  },

  async "Sound can be turned on again once a new connection's hello says there is sound"(page) {
    await page.evaluate(() => __says({ type: "hello", sound: "decoded on macOS only" }));
    assert.equal(await page.isDisabled("#sound"), true);
    await page.evaluate(() => __closes(1006));
    await page.clock.runFor(1100);
    await page.evaluate(() => __says({ type: "hello", sound: true }));
    assert.equal(await page.isDisabled("#sound"), false);
  },

  async "Sound turned on, off and on while the browser starts its audio leaves one connection for it, and none once off"(page) {
    await page.evaluate(() => {
      window.__resumes = [];
      window.AudioContext = class { resume() { return new Promise((resolve) => __resumes.push(resolve)); } };
    });
    const open = () => page.evaluate(() => __sockets.slice(1).filter((s) => s.readyState === WebSocket.OPEN).length);
    for (let i = 0; i < 3; i++) await page.click("#sound");
    await page.evaluate(() => __resumes.forEach((resolve) => resolve()));
    await page.clock.runFor(10);
    assert.equal(await open(), 1);
    await page.click("#sound");
    assert.equal(await open(), 0);
  },

  async "the sound's connection is opened again when it says nothing for 5 s, while the picture's goes on, and not once off"(page) {
    await shown(page, 0);
    await page.evaluate(() => { window.AudioContext = class { resume() { return Promise.resolve(); } }; });
    await page.click("#sound");
    await page.clock.runFor(10);
    await page.evaluate(() => __says({ type: "hello", sound: true }, 1));
    // The server's counts come each second on both connections, sound or none: kept while they come.
    for (let i = 0; i < 10; i++) { await page.evaluate(() => { __says({ type: "counts" }, 0); __says({ type: "counts" }, 1); }); await page.clock.runFor(1000); }
    assert.equal(await page.evaluate(() => __sockets.length), 2);
    // Then on the picture's alone.
    for (let i = 0; i < 7; i++) { await page.evaluate(() => __says({ type: "counts" }, 0)); await page.clock.runFor(1000); }
    assert.match(await page.getAttribute("#state", "class"), /\blive\b/);
    assert.equal(await page.evaluate(() => __sockets.length), 3);
    assert.equal(await page.evaluate(() => __sockets[1].readyState), 3);
    assert.equal(await page.evaluate(() => __sockets[2].readyState), 1);
    await page.click("#sound");
    await page.clock.runFor(30000);
    const sound = () => __sockets.filter((s) => s.sent.some((m) => m.includes('"only"')) && s.readyState !== 3).length;
    assert.equal(await page.evaluate(sound), 0);
  },

  async "in full screen the controls stay inside the window, on a phone and on a narrow desktop"(page) {
    const outside = () => page.evaluate(() => [...document.querySelectorAll("nav button")].map((b) => b.getBoundingClientRect()).filter((r) => r.width && (r.left < 0 || r.right > innerWidth)).length);
    for (const width of [400, 800]) {
      await page.setViewportSize({ width, height: 700 });
      assert.equal(await outside(), 0, `${width} px, not full screen`);
      await page.click("#full");
      await page.waitForFunction(() => document.fullscreenElement && document.body.classList.contains("filled"));
      assert.equal(await outside(), 0, `${width} px`);
      await page.click("#full");
      await page.waitForFunction(() => !document.fullscreenElement && !document.body.classList.contains("filled"));
    }
  },
};

(async () => {
  const only = process.argv[2];
  const browser = await chromium.launch();
  let failed = 0, ran = 0;
  for (const [name, check] of Object.entries(checks)) {
    if (only && !name.includes(only)) continue;
    ran++;
    const context = await browser.newContext();
    const page = await context.newPage();
    const errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    await page.clock.install();
    await page.addInitScript(FAKES);
    await page.route(URL, (route) => route.fulfill({ status: 200, contentType: "text/html; charset=utf-8", body: PAGE }));
    try {
      await page.goto(URL);
      await page.clock.runFor(10);
      await check(page);
      assert.deepEqual(errors, [], "errors in the page");
      console.log(`ok    ${name}`);
    } catch (e) {
      failed++;
      console.log(`FAIL  ${name}\n      ${String(e.message).split("\n").join("\n      ")}`);
    }
    await context.close();
  }
  await browser.close();
  if (!ran) { console.log(`no check is named with “${only}”`); process.exit(1); }
  console.log(failed ? `${failed} failed` : `all ${ran} passed`);
  process.exit(failed ? 1 : 0);
})();
