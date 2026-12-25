// Reads dates next to the page, which would otherwise stand still meanwhile. The work is done by
// the program from server/reader, whose src/wasm.rs says how to call it.
"use strict";

let reader = null;

async function load(address) {
  const response = await fetch(address);
  if (!response.ok) {
    throw new Error("The reader could not be downloaded.");
  }
  return new Uint8Array(await response.arrayBuffer());
}

/** Leaves bytes in the memory of the reader, which takes them from there. */
function pass(bytes) {
  const start = reader.room(bytes.length);
  new Uint8Array(reader.memory.buffer, start, bytes.length).set(bytes);
  return start;
}

function answer(length) {
  return new TextDecoder().decode(new Uint8Array(reader.memory.buffer, reader.answer(), length));
}

async function start(addresses) {
  const [program, find, read] = await Promise.all(addresses.map(load));
  const module = await WebAssembly.compile(program);
  // A library asks for functions that it only uses for measuring itself.
  const imports = {};
  for (const { module: from, name } of WebAssembly.Module.imports(module)) {
    (imports[from] ??= {})[name] = () => 0;
  }
  reader = (await WebAssembly.instantiate(module, imports)).exports;
  const problem = answer(reader.start(pass(find), find.length, pass(read), read.length));
  if (problem) {
    throw new Error(problem);
  }
  return {};
}

function read({ pixels, width, height, today }) {
  const began = performance.now();
  const text = answer(reader.read(pass(pixels), width, height, ...today));
  if (!text) {
    throw new Error("The reader did not work.");
  }
  return { ...JSON.parse(text), milliseconds: performance.now() - began };
}

self.addEventListener("message", async ({ data }) => {
  try {
    if (data.isNext) {
      reader.next();
    }
    self.postMessage(data.addresses ? await start(data.addresses) : read(data));
  } catch (error) {
    self.postMessage({ problem: error.message });
  }
});
