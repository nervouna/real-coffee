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

const GITHUB_TOTP_MARKUP: Record<string, string> = {
  type: "text",
  name: "app_otp",
  id: "app_totp",
  autocomplete: "off",
  inputmode: "numeric",
  placeholder: "XXXXXX",
};

function singleFieldForm(doc: MockDocument, attributes: Record<string, string>) {
  const form = doc.createElement("form");
  const input = doc.createElement("input");
  for (const [key, value] of Object.entries(attributes)) {
    input.setAttribute(key, value);
  }
  form.appendChild(input);
  doc.body.appendChild(form);
  return input as unknown as HTMLInputElement;
}

test("detectForms treats the GitHub two-factor field as a totpStep", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = singleFieldForm(doc, GITHUB_TOTP_MARKUP);
    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.kind, "totpStep");
    assert.equal(forms[0]?.totpField, input);
  } finally {
    restore();
  }
});

for (const name of [
  "otp_code",
  "mfa_token",
  "sms_otp",
  "one_time_password",
  "one-time-code",
  "onetimecode",
  "OneTimePassword",
]) {
  test(`detectForms treats a text field named ${name} as a totpStep`, () => {
    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      const input = singleFieldForm(doc, { type: "text", name, autocomplete: "off" });
      const forms = detectForms(doc as unknown as Document);
      assert.equal(forms.length, 1);
      assert.equal(forms[0]?.kind, "totpStep");
      assert.equal(forms[0]?.totpField, input);
    } finally {
      restore();
    }
  });
}

for (const name of ["login_otp", "email_otp", "user_otp", "account_otp"]) {
  test(`detectForms treats a lone field named ${name} as a totpStep`, () => {
    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      const input = singleFieldForm(doc, { type: "text", name });
      const forms = detectForms(doc as unknown as Document);
      assert.equal(forms.length, 1);
      assert.equal(forms[0]?.kind, "totpStep");
      assert.equal(forms[0]?.totpField, input);
    } finally {
      restore();
    }
  });
}

test("detectForms treats otp_code with an email placeholder as a totpStep", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = singleFieldForm(doc, {
      type: "text",
      name: "otp_code",
      placeholder: "Code sent to your email",
    });
    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.kind, "totpStep");
    assert.equal(forms[0]?.totpField, input);
  } finally {
    restore();
  }
});

for (const name of ["otp_user", "otp_email"]) {
  test(`detectForms keeps ${name} a username field beside a password field`, () => {
    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      const form = doc.createElement("form");
      const field = doc.createElement("input");
      field.setAttribute("type", "text");
      field.setAttribute("name", name);
      const pass = doc.createElement("input");
      pass.setAttribute("type", "password");
      form.appendChild(field);
      form.appendChild(pass);
      doc.body.appendChild(form);
      const forms = detectForms(doc as unknown as Document);
      assert.equal(forms.length, 1);
      assert.equal(forms[0]?.kind, "login");
      assert.equal(forms[0]?.usernameField, field as unknown as HTMLInputElement);
      assert.equal(forms[0]?.totpField ?? null, null);
    } finally {
      restore();
    }
  });

  test(`detectForms does not take a lone ${name} field as a totpField`, () => {
    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      singleFieldForm(doc, { type: "text", name });
      const forms = detectForms(doc as unknown as Document);
      for (const f of forms) {
        assert.equal(f.totpField ?? null, null);
      }
    } finally {
      restore();
    }
  });
}

test("detectForms reads the username veto from the id as well as the name", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const field = doc.createElement("input");
    field.setAttribute("type", "text");
    field.setAttribute("id", "otp_user");
    const pass = doc.createElement("input");
    pass.setAttribute("type", "password");
    form.appendChild(field);
    form.appendChild(pass);
    doc.body.appendChild(form);
    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.kind, "login");
    assert.equal(forms[0]?.usernameField, field as unknown as HTMLInputElement);
    assert.equal(forms[0]?.totpField ?? null, null);
  } finally {
    restore();
  }
});

test("detectForms treats a lone field with id login_otp as a totpStep", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = singleFieldForm(doc, { type: "text", id: "login_otp" });
    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.kind, "totpStep");
    assert.equal(forms[0]?.totpField, input);
  } finally {
    restore();
  }
});

test("detectForms keeps otp_user a username field and snake_case search and captcha fields unclassified", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const otpUser = doc.createElement("input");
    otpUser.setAttribute("type", "text");
    otpUser.setAttribute("name", "otp_user");
    const search = doc.createElement("input");
    search.setAttribute("type", "text");
    search.setAttribute("name", "search_query");
    const captcha = doc.createElement("input");
    captcha.setAttribute("type", "text");
    captcha.setAttribute("name", "captcha_response");
    const pass = doc.createElement("input");
    pass.setAttribute("type", "password");
    form.appendChild(otpUser);
    form.appendChild(search);
    form.appendChild(captcha);
    form.appendChild(pass);
    doc.body.appendChild(form);

    const forms = detectForms(doc as unknown as Document);
    assert.equal(forms.length, 1);
    assert.equal(forms[0]?.kind, "login");
    assert.equal(forms[0]?.usernameField, otpUser as unknown as HTMLInputElement);
    assert.equal(forms[0]?.totpField ?? null, null);
  } finally {
    restore();
  }
});

for (const name of ["search_query", "captcha_response", "recaptcha_token"]) {
  test(`detectForms does not take a ${name} field beside a password field as the username`, () => {
    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      const form = doc.createElement("form");
      const noise = doc.createElement("input");
      noise.setAttribute("type", "text");
      noise.setAttribute("name", name);
      const pass = doc.createElement("input");
      pass.setAttribute("type", "password");
      form.appendChild(noise);
      form.appendChild(pass);
      doc.body.appendChild(form);
      const forms = detectForms(doc as unknown as Document);
      assert.equal(forms.length, 1);
      assert.equal(forms[0]?.usernameField ?? null, null);
    } finally {
      restore();
    }
  });
}
