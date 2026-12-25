// Passkeys, invites and copying a link. The rest of the pages works without a script, see app.js.
"use strict";

const problem = document.getElementById("problem");

function toBytes(text) {
  const base64 = text.replaceAll("-", "+").replaceAll("_", "/");
  return Uint8Array.from(atob(base64), (character) => character.charCodeAt(0));
}

function toText(buffer) {
  const characters = Array.from(new Uint8Array(buffer), (byte) => String.fromCharCode(byte));
  return btoa(characters.join("")).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

async function usePasskey(form) {
  const options = JSON.parse(form.dataset.options);
  options.challenge = toBytes(options.challenge);
  const withBytes = (known) => ({ ...known, id: toBytes(known.id) });
  if (form.dataset.passkey === "get") {
    options.allowCredentials = (options.allowCredentials ?? []).map(withBytes);
    return navigator.credentials.get({ publicKey: options });
  }
  options.user.id = toBytes(options.user.id);
  options.excludeCredentials = (options.excludeCredentials ?? []).map(withBytes);
  const typed = form.querySelector("[data-user-name]");
  if (typed) {
    options.user.name = typed.value.trim();
  }
  options.user.displayName = options.user.name;
  return navigator.credentials.create({ publicKey: options });
}

// By hand, because PublicKeyCredential.toJSON fails with some password managers.
function describe(credential) {
  const response = {};
  for (const part of [
    "clientDataJSON",
    "attestationObject",
    "authenticatorData",
    "signature",
    "userHandle",
  ]) {
    if (credential.response[part]) {
      response[part] = toText(credential.response[part]);
    }
  }
  const id = toText(credential.rawId);
  return JSON.stringify({ id, rawId: id, type: credential.type, response });
}

function explain(error) {
  switch (error.name) {
    case "InvalidStateError":
      return "This device already has a passkey for you.";
    case "NotAllowedError":
      return "No passkey was used. Please try again.";
    case "SecurityError":
      return "Passkeys do not work at this address.";
    default:
      return `The passkey did not work: ${error.message}`;
  }
}

for (const form of document.querySelectorAll("form[data-passkey]")) {
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const button = form.querySelector("button");
    button.disabled = true;
    problem.textContent = "";
    try {
      if (!window.PublicKeyCredential) {
        throw new Error("this browser does not support them.");
      }
      form.elements.passkey.value = describe(await usePasskey(form));
      // Does not come back here, unlike a click on the button.
      form.submit();
    } catch (error) {
      problem.textContent = explain(error);
      button.disabled = false;
    }
  });
}

// The page can come back from the browser's memory, with the button still off.
window.addEventListener("pageshow", () => {
  for (const button of document.querySelectorAll("form[data-passkey] button")) {
    button.disabled = false;
  }
});

const invite = document.querySelector("form[data-invite]");
if (invite) {
  const open = () => {
    const token = location.hash.slice(1);
    if (token) {
      invite.elements.token.value = token;
      invite.submit();
    } else {
      problem.textContent = "This link is not complete. Copy all of it, or ask for a new one.";
    }
  };
  invite.addEventListener("submit", (event) => {
    event.preventDefault();
    open();
  });
  window.addEventListener("hashchange", open);
  open();
}

for (const button of document.querySelectorAll("[data-copy]")) {
  const field = document.getElementById(button.dataset.copy);
  button.addEventListener("click", async () => {
    field.select();
    try {
      await navigator.clipboard.writeText(field.value);
      document.getElementById("copied").textContent = "Copied.";
    } catch {
      document.getElementById("copied").textContent = "Copy the selected text.";
    }
  });
}

for (const button of document.querySelectorAll("[data-share]")) {
  const field = document.getElementById(button.dataset.share);
  button.hidden = !navigator.share;
  button.addEventListener("click", () => navigator.share({ url: field.value }).catch(() => {}));
}
