import assert from "node:assert/strict";
import test from "node:test";
import { detectForms, observeForms } from "../src/content/formDetector.ts";
import { MockDocument, installDomGlobals } from "./content/domShim.ts";

test("detectForms identifies login username/password, multi-step username, and TOTP inputs", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();

    const loginForm = doc.createElement("form");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "email");
    userInput.setAttribute("name", "email");
    const passInput = doc.createElement("input");
    passInput.setAttribute("type", "password");
    passInput.setAttribute("autocomplete", "current-password");
    loginForm.appendChild(userInput);
    loginForm.appendChild(passInput);
    doc.body.appendChild(loginForm);

    const stepForm = doc.createElement("form");
    const stepUser = doc.createElement("input");
    stepUser.setAttribute("type", "text");
    stepUser.setAttribute("autocomplete", "username");
    stepForm.appendChild(stepUser);
    doc.body.appendChild(stepForm);

    const totpForm = doc.createElement("form");
    const totpInput = doc.createElement("input");
    totpInput.setAttribute("type", "text");
    totpInput.setAttribute("autocomplete", "one-time-code");
    totpForm.appendChild(totpInput);
    doc.body.appendChild(totpForm);

    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 3);
    assert.equal(forms[0]?.kind, "login");
    assert.equal(forms[0]?.usernameField, userInput as unknown as HTMLInputElement);
    assert.equal(forms[0]?.passwordField, passInput as unknown as HTMLInputElement);
    assert.equal(forms[1]?.kind, "usernameStep");
    assert.equal(forms[1]?.usernameField, stepUser as unknown as HTMLInputElement);
    assert.equal(forms[1]?.passwordField, null);
    assert.equal(forms[2]?.kind, "totpStep");
    assert.equal(forms[2]?.totpField, totpInput as unknown as HTMLInputElement);
  } finally {
    restore();
  }
});

test("detectForms excludes search boxes, hidden inputs, and disabled fields", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();

    const searchForm = doc.createElement("form");
    const searchInput = doc.createElement("input");
    searchInput.setAttribute("type", "search");
    searchInput.setAttribute("name", "q");
    const searchRoleInput = doc.createElement("input");
    searchRoleInput.setAttribute("type", "text");
    searchRoleInput.setAttribute("role", "searchbox");
    searchRoleInput.setAttribute("aria-label", "Search vault");
    const hiddenPass = doc.createElement("input");
    hiddenPass.setAttribute("type", "password");
    hiddenPass.style.display = "none";
    const disabledUser = doc.createElement("input");
    disabledUser.setAttribute("type", "email");
    (disabledUser as unknown as { disabled: boolean }).disabled = true;

    searchForm.appendChild(searchInput);
    searchForm.appendChild(searchRoleInput);
    searchForm.appendChild(hiddenPass);
    searchForm.appendChild(disabledUser);
    doc.body.appendChild(searchForm);

    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 0);
  } finally {
    restore();
  }
});

test("detectForms recognizes new-password fields and formless SPA inputs", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const container = doc.createElement("div");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "text");
    userInput.setAttribute("name", "username");
    const newPass = doc.createElement("input");
    newPass.setAttribute("type", "password");
    newPass.setAttribute("autocomplete", "new-password");
    container.appendChild(userInput);
    container.appendChild(newPass);
    doc.body.appendChild(container);

    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.form, null);
    assert.equal(forms[0]?.usernameField, userInput as unknown as HTMLInputElement);
    assert.equal(forms[0]?.passwordField, newPass as unknown as HTMLInputElement);
    assert.equal(forms[0]?.newPasswordField, newPass as unknown as HTMLInputElement);
    assert.equal(forms[0]?.kind, "passwordChange");
  } finally {
    restore();
  }
});

test("observeForms debounces dynamic SPA form insertions", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    let scans = 0;
    const handle = observeForms(
      doc.body as unknown as Node,
      () => {
        scans += 1;
      },
      25,
    );

    const form = doc.createElement("form");
    const user = doc.createElement("input");
    user.setAttribute("type", "email");
    const pass = doc.createElement("input");
    pass.setAttribute("type", "password");
    form.appendChild(user);
    form.appendChild(pass);
    doc.body.appendChild(form);
    doc.body.appendChild(doc.createElement("div"));

    await new Promise((resolve) => setTimeout(resolve, 60));
    assert.equal(scans, 1);
    handle.disconnect();
  } finally {
    restore();
  }
});
