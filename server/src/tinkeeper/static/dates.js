// Reads expiry dates in the picture of the camera, on this device. The page for scanning loads this
// only when somebody wants it. The work is done in dates-worker.js, see server/reader/README.md.

const LONGEST_SIDE = 1400;

/** What of a video is in the frame over it, as large as the camera has it. */
function cutOut(video, frame) {
  const [seen, wanted] = [video, frame].map((it) => it.getBoundingClientRect());
  const { videoWidth, videoHeight } = video;
  const shown = Math.max(seen.width / videoWidth, seen.height / videoHeight);
  const middle = (box, start, size) => box[start] + box[size] / 2;
  const [width, height] = [wanted.width / shown, wanted.height / shown];
  const left = videoWidth / 2 + (middle(wanted, "left", "width") - middle(seen, "left", "width")) / shown - width / 2;
  const top = videoHeight / 2 + (middle(wanted, "top", "height") - middle(seen, "top", "height")) / shown - height / 2;
  const scale = Math.min(1, LONGEST_SIDE / Math.max(width, height));
  const canvas = new OffscreenCanvas(Math.round(width * scale), Math.round(height * scale));
  const context = canvas.getContext("2d", { willReadFrequently: true });
  context.drawImage(video, left, top, width, height, 0, 0, canvas.width, canvas.height);
  const { data } = context.getImageData(0, 0, canvas.width, canvas.height);
  return { pixels: new Uint8Array(data.buffer), width: canvas.width, height: canvas.height };
}

function today() {
  const now = new Date();
  return [now.getFullYear(), now.getMonth() + 1, now.getDate()];
}

export class DateReader {
  #worker;
  /** Questions without an answer. They are answered in the same order. */
  #waiting = [];

  /** Downloads what it needs. `worker` and `files` are addresses. */
  static async start(worker, files) {
    const reader = new DateReader(worker);
    try {
      await reader.#ask({ addresses: files });
    } catch (error) {
      reader.stop();
      throw error;
    }
    return reader;
  }

  constructor(address) {
    this.#worker = new Worker(address);
    this.#worker.addEventListener("message", ({ data }) => {
      const { resolve, reject } = this.#waiting.shift();
      data.problem === undefined ? resolve(data) : reject(new Error(data.problem));
    });
    this.#worker.addEventListener("error", () => this.#fail());
  }

  #fail() {
    for (const { reject } of this.#waiting.splice(0)) {
      reject(new Error("The date reader does not work in this browser."));
    }
  }

  #ask(question, transfer = []) {
    return new Promise((resolve, reject) => {
      this.#waiting.push({ resolve, reject });
      this.#worker.postMessage(question, transfer);
    });
  }

  /** `isNext`: the package before was another one. The answer is `Reading` in server/reader. */
  read(video, frame, isNext) {
    const { pixels, width, height } = cutOut(video, frame);
    return this.#ask({ pixels, width, height, today: today(), isNext }, [pixels.buffer]);
  }

  stop() {
    this.#worker.terminate();
    this.#fail();
  }
}
