// The camera of the page for scanning. The server makes the list and decides everything about it:
// each scan is sent as the same form that also works by hand, and the answer is put into the list.
// Each has an id, so sending it again if the answer did not arrive does not count it twice.

const form = document.getElementById("scan");
const list = document.getElementById("rows");
const statusLine = document.getElementById("status");
const camera = document.getElementById("camera");
const video = camera.querySelector("video");
const light = document.getElementById("light");
const note = document.getElementById("camera-note");

const NO_ANSWER = "Not stored: the server did not answer.";

function say(text, isProblem = false) {
  // Also said again if it is the same as before.
  statusLine.replaceChildren();
  statusLine.append(Object.assign(document.createElement("span"), { textContent: text }));
  statusLine.classList.toggle("problem", isProblem);
}

// Sending

class Refused extends Error {}
class SignedOut extends Error {}

async function send(address, fields) {
  const body = new URLSearchParams({ ...fields, only_rows: "true" });
  const signal = AbortSignal.timeout(20_000);
  const response = await fetch(address, { method: "POST", body, redirect: "manual", signal });
  if (response.type === "opaqueredirect") {
    throw new SignedOut("You are signed out. Sign in, then send it again.");
  }
  const answer = new DOMParser().parseFromString(await response.text(), "text/html");
  const rows = [...answer.querySelectorAll("li[data-row]")];
  if (rows.length === 0 && response.status >= 400 && response.status < 500) {
    throw new Refused(answer.querySelector("main p")?.textContent ?? "This did not work.");
  }
  if (rows.length === 0) {
    throw new Error(NO_ANSWER);
  }
  return rows;
}

function explain(error) {
  return error instanceof Refused || error instanceof SignedOut ? error.message : NO_ANSWER;
}

/** Puts rows in the place of `old`. */
function show(rows, old, hadFocus = old.contains(document.activeElement)) {
  for (const row of rows) {
    const same = list.querySelector(`[data-row="${CSS.escape(row.dataset.row)}"]`);
    if (same !== old) {
      same?.remove();
    }
  }
  old.replaceWith(...rows);
  if (hadFocus) {
    rows[0].focus();
  }
  const undated = rows.find((row) => "expiry" in row.dataset);
  // What was scanned after it is already in front of the camera.
  if (undated && ![...unsent.values()].some((entry) => entry.isWaiting)) {
    lookForDate(undated);
  } else if (undatedRow === old) {
    lookForDate(null);
  }
  const isProblem = rows.some((row) => "problem" in row.dataset);
  const says = rows.map((row) => row.dataset.says);
  if (undated && undatedRow === undated && reader && !isProblem) {
    says.push(HOLD_DATE);
  }
  say(says.join(". "), isProblem);
  navigator.vibrate?.(isProblem ? [60, 60, 60] : 40);
}

/** Scans that are not stored, by their row. One after the other, in the order they were made:
    what is put in has to be there before it is taken out. */
const unsent = new Map();
let isSending = false;

function scan(code) {
  lookForDate(null);
  const { id: field, mode } = form.elements;
  const row = document.createElement("li");
  row.innerHTML = '<div class="text"><span class="name"></span><div class="secondary"></div></div>';
  row.querySelector(".name").textContent = code;
  list.prepend(row);
  unsent.set(row, { id: field.value, code, mode: mode.value, isWaiting: true });
  field.value = crypto.randomUUID();
  sendAll();
}

function showUnsent(row, error) {
  const detail = row.querySelector(".secondary");
  detail.textContent = error ? explain(error) : "Sending…";
  detail.classList.toggle("error", Boolean(error));
  row.querySelector(".actions")?.remove();
  if (error) {
    const actions = document.createElement("div");
    actions.className = "actions";
    if (error instanceof SignedOut) {
      // Not here, where what was not sent would be lost.
      const link = document.createElement("a");
      Object.assign(link, { className: "button", href: "/login", target: "_blank" });
      link.textContent = "Sign in";
      actions.append(link);
    }
    const button = document.createElement("button");
    button.className = "soft";
    button.textContent = "Send again";
    button.addEventListener("click", () => {
      unsent.get(row).isWaiting = true;
      showUnsent(row);
      sendAll();
    });
    actions.append(button);
    row.append(actions);
  }
}

async function sendAll() {
  if (isSending) {
    return;
  }
  isSending = true;
  let next;
  while ((next = [...unsent].find(([, entry]) => entry.isWaiting))) {
    const [row, entry] = next;
    entry.isWaiting = false;
    showUnsent(row);
    try {
      const { id, code, mode } = entry;
      const rows = await send(form.action, { id, code, mode });
      unsent.delete(row);
      show(rows, row);
    } catch (error) {
      showUnsent(row, error);
      say(explain(error), true);
      navigator.vibrate?.([60, 60, 60]);
    }
  }
  isSending = false;
}

window.addEventListener("online", () => {
  for (const entry of unsent.values()) {
    entry.isWaiting = true;
  }
  sendAll();
});

window.addEventListener("beforeunload", (event) => {
  if (unsent.size > 0 || list.querySelector("[data-open]")) {
    event.preventDefault();
  }
});

/** The buttons in a row. */
function answer(rowForm, button) {
  const fields = Object.fromEntries(new FormData(rowForm));
  if (button?.name) {
    fields[button.name] = button.value;
  }
  return change(rowForm.closest("li"), rowForm.action, fields, button);
}

/** If the answer does not arrive, the button can be pressed again. */
async function change(row, address, fields, button) {
  // Turning off the button takes it away.
  const hadFocus = row.contains(document.activeElement);
  const buttons = [...row.querySelectorAll("button"), ...suggestion.querySelectorAll("button")];
  const turn = (isOn) => {
    for (const each of buttons) {
      each.disabled = !isOn;
    }
  };
  turn(false);
  try {
    show(await send(address, fields), row, hadFocus);
    turn(true);
  } catch (error) {
    turn(true);
    if (hadFocus) {
      button?.focus();
    }
    say(explain(error), true);
  }
}

// Reading barcodes. The values were measured, see "Web interface" in docs/design.md.

const FORMATS = {
  // Without UPC-E, which is read into other things too often. It can be typed.
  formats: ["EAN13", "EAN8", "UPCA"],
  tryHarder: true,
  minLineCount: 3,
};
/** Bars in a slanted picture are found in one that is turned, in degrees. */
const TURNS = [18, -18, 40, -40];
const LONGEST_SIDE = 1280;
const PAUSE = 60;
/** How often a code has to be read. Another one while the last is still there is rarely right. */
const READINGS = 2;
const READINGS_OF_ANOTHER = 4;
/** After this time without it, in milliseconds, it counts as the next item. */
const GONE = 1500;

const canvas = document.createElement("canvas");
const context = canvas.getContext("2d", { willReadFrequently: true });
const inView = new Map();
let stream = null;
let isStarting = false;
let turn = 0;

function draw(degrees) {
  // Only what can be seen on the page, or something next to it would be scanned. While a date is
  // looked for, the video is larger than what is seen of it.
  const { videoWidth, videoHeight } = video;
  const { width: shownWidth, height: shownHeight } = video.getBoundingClientRect();
  const shown = Math.max(shownWidth / videoWidth, shownHeight / videoHeight);
  const width = camera.clientWidth / shown;
  const height = camera.clientHeight / shown;
  const scale = Math.min(1, LONGEST_SIDE / Math.max(width, height));
  canvas.width = Math.round(width * scale);
  canvas.height = Math.round(height * scale);
  context.translate(canvas.width / 2, canvas.height / 2);
  context.rotate((degrees * Math.PI) / 180);
  context.scale(scale, scale);
  context.drawImage(video, -videoWidth / 2, -videoHeight / 2);
  return context.getImageData(0, 0, canvas.width, canvas.height);
}

async function readPicture() {
  const straight = await ZXingWASM.readBarcodes(draw(0), FORMATS);
  if (straight.length > 0) {
    return straight;
  }
  turn = (turn + 1) % TURNS.length;
  return ZXingWASM.readBarcodes(draw(TURNS[turn]), FORMATS);
}

function found(code) {
  const now = performance.now();
  for (const [other, seen] of inView) {
    if (now - seen.last > GONE) {
      inView.delete(other);
    }
  }
  const isAnother = [...inView].some(([other, seen]) => other !== code && seen.isCounted);
  const seen = inView.get(code) ?? { readings: 0, isCounted: false };
  seen.readings += 1;
  seen.last = now;
  inView.set(code, seen);
  if (!seen.isCounted && seen.readings >= (isAnother ? READINGS_OF_ANOTHER : READINGS)) {
    seen.isCounted = true;
    scan(code);
  }
}

async function readAll(current) {
  while (stream === current) {
    if (video.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA && video.clientWidth > 0) {
      const codes = await readPicture();
      if (stream !== current) {
        return;
      }
      // Further ones in the same picture are mostly the same barcode, read wrong.
      if (codes.length > 0) {
        found(codes[0].text);
      }
    }
    await new Promise((resolve) => setTimeout(resolve, PAUSE));
  }
}

// Reading dates, if the server has the files for it. It only starts when somebody wants it, because
// the browser then downloads 7 MB. After something was put in, its date is looked for until the next
// barcode. Somebody has to confirm it, and then it is sent as the same form that is in the row.

const datesButton = document.getElementById("dates");
const skipButton = document.getElementById("skip");
const suggestion = document.getElementById("suggestion");
const [setButton, refuseButton] = suggestion.querySelectorAll("button");
const DATES_WANTED = "reads-dates";
const DATES_SIZE = { width: { ideal: 3840 }, height: { ideal: 2160 } };
const HOLD_DATE = "Hold its expiry date in the frame, or scan the next barcode.";

let reader = null;
let wantsDates = Boolean(datesButton) && localStorage.getItem(DATES_WANTED) === "yes";
/** The row whose date is looked for, also before the reader is there. */
let undatedRow = null;
/** Changes with each row, so that an answer about the one before is dropped. */
let search = null;

function inWords(date) {
  return new Date(`${date}T12:00`).toLocaleDateString("en-GB", { dateStyle: "long" });
}

/** The row to look for, or null to stop. */
function lookForDate(row) {
  undatedRow = row;
  search = null;
  const hadFocus = suggestion.contains(document.activeElement) || document.activeElement === skipButton;
  suggestion.hidden = true;
  const isLooking = Boolean(row && reader);
  camera.classList.toggle("looking", isLooking);
  skipButton.hidden = !isLooking;
  if (hadFocus) {
    datesButton.focus({ preventScroll: true });
  }
  if (isLooking) {
    search = { row, refused: new Set(), pictures: 0 };
    readDates(search);
  }
}

async function readDates(current) {
  try {
    while (search === current && !current.date) {
      if (stream && video.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA && video.clientWidth > 0) {
        const reading = await reader.read(video, camera.querySelector(".frame"), current.pictures === 0);
        current.pictures += 1;
        const date = reading.date ?? reading.passed;
        if (search === current && reading.is_sure && !current.refused.has(date)) {
          suggest(current, date, reading.date === null);
        }
      }
      await new Promise((resolve) => setTimeout(resolve, PAUSE));
    }
  } catch (error) {
    if (search === current) {
      stopDates();
      say(error.message, true);
    }
  }
}

function suggest(current, date, hasPassed) {
  current.date = date;
  suggestion.querySelector("p").textContent = inWords(date);
  suggestion.hidden = false;
  const question = hasPassed ? "This date has passed. Is it the expiry date?" : "Is this the expiry date?";
  say(`${inWords(date)}. ${question}`);
  navigator.vibrate?.(40);
}

async function startDates() {
  datesButton.disabled = true;
  try {
    const { dates, datesWorker, datesFiles } = camera.dataset;
    const { DateReader } = await import(dates);
    reader = await DateReader.start(datesWorker, datesFiles.split(" "));
    datesButton.setAttribute("aria-pressed", "true");
    lookForDate(undatedRow);
  } finally {
    datesButton.disabled = false;
  }
}

function stopDates() {
  reader?.stop();
  reader = null;
  datesButton.setAttribute("aria-pressed", "false");
  lookForDate(undatedRow);
}

datesButton?.addEventListener("click", async () => {
  wantsDates = !reader;
  localStorage.setItem(DATES_WANTED, wantsDates ? "yes" : "no");
  if (!wantsDates) {
    stopDates();
    say("Dates are not read any more.");
    return;
  }
  say("Getting ready to read dates. The first time, this downloads about 7 MB.");
  try {
    // Small print needs as many pixels as there are, but it also works without.
    await Promise.all([startDates(), stream?.getVideoTracks()[0].applyConstraints(DATES_SIZE).catch(() => {})]);
    say(undatedRow ? HOLD_DATE : "After something is put in, its expiry date is read, too.");
  } catch (error) {
    say(error.message, true);
  }
});

skipButton?.addEventListener("click", () => {
  lookForDate(null);
  say("No date. Scan the next barcode.");
});

setButton.addEventListener("click", async () => {
  const { row, date } = search;
  const hadFocus = document.activeElement === setButton;
  await change(row, row.dataset.expiry, { expires_on: date });
  if (hadFocus) {
    (suggestion.hidden ? datesButton : setButton).focus({ preventScroll: true });
  }
});

refuseButton.addEventListener("click", () => {
  search.refused.add(search.date);
  search.date = null;
  if (document.activeElement === refuseButton) {
    skipButton.focus({ preventScroll: true });
  }
  suggestion.hidden = true;
  say(HOLD_DATE);
  readDates(search);
});

// The camera

function explainCamera(error) {
  switch (error.name) {
    case "NotAllowedError":
      return "This page may not use the camera. Allow it in the settings of the browser for this page, then try again.";
    case "NotFoundError":
    case "OverconstrainedError":
      return "No camera was found. You can type the barcode instead.";
    case "NotReadableError":
    case "AbortError":
      return "The camera did not start. Close other apps that use it, then try again.";
    default:
      return "Reading barcodes with the camera does not work in this browser. You can type them instead.";
  }
}

function stop() {
  for (const track of stream?.getTracks() ?? []) {
    track.stop();
  }
  stream = null;
  video.srcObject = null;
  camera.hidden = true;
}

function fail(message, canTryAgain = true) {
  stop();
  note.querySelector("p").textContent = message;
  note.querySelector("button").hidden = !canTryAgain;
  note.hidden = false;
}

async function start() {
  if (stream || isStarting || document.hidden) {
    return;
  }
  if (!window.isSecureContext) {
    fail("Browsers only allow the camera at addresses that start with https. You can type the barcode instead.", false);
    return;
  }
  isStarting = true;
  try {
    if (!navigator.mediaDevices?.getUserMedia || !window.ZXingWASM) {
      throw new Error("Not supported");
    }
    const picture = {
      facingMode: { ideal: "environment" },
      ...(wantsDates ? DATES_SIZE : { width: { ideal: 1920 }, height: { ideal: 1080 } }),
    };
    stream = await navigator.mediaDevices.getUserMedia({ video: picture });
    if (document.hidden) {
      stop();
      return;
    }
    const current = stream;
    const [track] = current.getVideoTracks();
    track.addEventListener("ended", () => {
      if (stream === current) {
        fail("The camera was stopped.");
      }
    });
    note.hidden = true;
    camera.hidden = false;
    video.srcObject = current;
    await video.play();
    light.hidden = !track.getCapabilities?.().torch;
    light.setAttribute("aria-pressed", "false");
    await ZXingWASM.prepareZXingModule({
      overrides: { locateFile: () => camera.dataset.reader },
      fireImmediately: true,
    });
    say("Hold a barcode in front of the camera.");
    readAll(current).catch((error) => fail(explainCamera(error)));
    if (wantsDates && !reader && !datesButton.disabled) {
      startDates().catch((error) => say(error.message, true));
    }
  } catch (error) {
    // Leaving the page stops it, too.
    if (!document.hidden) {
      fail(explainCamera(error));
    }
  } finally {
    isStarting = false;
  }
}

light.addEventListener("click", async () => {
  const isOn = light.getAttribute("aria-pressed") !== "true";
  try {
    await stream.getVideoTracks()[0].applyConstraints({ advanced: [{ torch: isOn }] });
    light.setAttribute("aria-pressed", String(isOn));
  } catch {
    light.hidden = true;
  }
});

note.querySelector("button").addEventListener("click", start);
document.addEventListener("visibilitychange", () => (document.hidden ? stop() : start()));
window.addEventListener("pagehide", stop);
// Back from the browser's memory. Otherwise it starts below.
window.addEventListener("pageshow", (event) => event.persisted && start());

// Browsers only have crypto.randomUUID where they also allow the camera. Without it, the forms
// load the page, as without a script.
if (crypto.randomUUID) {
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const { code } = form.elements;
    scan(code.value.trim());
    code.value = "";
  });
  list.addEventListener("submit", (event) => {
    event.preventDefault();
    answer(event.target, event.submitter);
  });
}
start();
