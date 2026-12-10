(function () {
  "use strict";

  var app = document.getElementById("app");
  var EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

  var ROUTES = {
    "/login": { template: "tpl-login", title: "StoryWave — Войдите в свою библиотеку" },
    "/forgot-password": { template: "tpl-forgot", title: "StoryWave — Восстановление доступа" }
  };

  function normalizePath(path) {
    if (path === "/" || path === "") return "/login";
    var clean = path.replace(/\/+$/, "") || "/login";
    if (clean === "/register") return "/login";
    return clean;
  }

  function render(path) {
    var route = ROUTES[normalizePath(path)] || ROUTES["/login"];
    var tpl = document.getElementById(route.template);
    app.innerHTML = "";
    app.appendChild(tpl.content.cloneNode(true));
    document.title = route.title;
    wireView();
  }

  function navigate(path, replace) {
    var target = normalizePath(path);
    if (replace) {
      history.replaceState({}, "", target);
    } else {
      history.pushState({}, "", target);
    }
    render(target);
  }

  document.addEventListener("click", function (event) {
    var link = event.target.closest("[data-route]");
    if (!link) return;
    event.preventDefault();
    navigate(link.getAttribute("href"), false);
  });

  window.addEventListener("popstate", function () {
    render(location.pathname);
  });

  function setFieldError(form, name, message) {
    var input = form.querySelector('[name="' + name + '"]');
    var error = form.querySelector('[data-error="' + name + '"]');
    if (error) error.textContent = message || "";
    var field = input ? input.closest(".field") : null;
    if (field) field.classList.toggle("has-error", !!message);
  }

  function setFormError(form, message) {
    var error = form.querySelector('[data-error="form"]');
    if (error) error.textContent = message || "";
  }

  function setLoading(form, isLoading) {
    var btn = form.querySelector(".btn--primary");
    if (!btn) return;
    btn.disabled = isLoading;
    btn.querySelector(".btn__spinner").hidden = !isLoading;
    btn.querySelector(".btn__label").style.opacity = isLoading ? "0.6" : "1";
  }

  function showSuccess(title, text) {
    var tpl = document.getElementById("tpl-success");
    app.innerHTML = "";
    app.appendChild(tpl.content.cloneNode(true));
    app.querySelector("[data-success-title]").textContent = title;
    app.querySelector("[data-success-text]").textContent = text;
    app.querySelector("[data-success-back]").addEventListener("click", function () {
      navigate("/login", false);
    });
  }

  function wireView() {
    var card = app.querySelector(".auth-card");
    if (!card) return;

    var toggle = card.querySelector("[data-toggle-password]");
    if (toggle) {
      toggle.addEventListener("click", function () {
        var input = toggle.closest(".field__control").querySelector("input");
        var isPassword = input.type === "password";
        input.type = isPassword ? "text" : "password";
        toggle.querySelector(".icon-eye").hidden = isPassword;
        toggle.querySelector(".icon-eye-off").hidden = !isPassword;
        toggle.setAttribute("aria-label", isPassword ? "Скрыть пароль" : "Показать пароль");
      });
    }

    var view = card.getAttribute("data-view");
    var form = card.querySelector(".auth-form");
    if (!form) return;

    form.addEventListener("submit", function (event) {
      event.preventDefault();
      if (view === "login") return handleLogin(form);
      if (view === "forgot") return handleForgot(form);
    });
  }

  function handleLogin(form) {
    var email = form.email.value.trim();
    var password = form.password.value;
    setFieldError(form, "email", "");
    setFieldError(form, "password", "");
    setFormError(form, "");

    var hasError = false;
    if (!email) {
      setFieldError(form, "email", "Укажите электронную почту.");
      hasError = true;
    } else if (!EMAIL_RE.test(email)) {
      setFieldError(form, "email", "Проверьте формат почты.");
      hasError = true;
    }
    if (!password) {
      setFieldError(form, "password", "Введите пароль.");
      hasError = true;
    }
    if (hasError) return;

    try {
      if (form.remember.checked) {
        localStorage.setItem("storywave_remember_email", email);
      } else {
        localStorage.removeItem("storywave_remember_email");
      }
    } catch (e) {
      /* storage may be unavailable (private mode) */
    }

    setLoading(form, true);
    setTimeout(function () {
      setLoading(form, false);
      setFormError(form, "Не удалось войти. Проверьте email и пароль и повторите попытку.");
    }, 700);
  }

  function handleForgot(form) {
    var email = form.email.value.trim();
    setFieldError(form, "email", "");
    setFormError(form, "");

    if (!email) {
      setFieldError(form, "email", "Укажите электронную почту.");
      return;
    }
    if (!EMAIL_RE.test(email)) {
      setFieldError(form, "email", "Проверьте формат почты.");
      return;
    }

    setLoading(form, true);
    setTimeout(function () {
      setLoading(form, false);
      showSuccess("Проверьте почту", "Если адрес " + email + " зарегистрирован в системе, на него отправлена ссылка для восстановления доступа.");
    }, 700);
  }

  (function initialRoute() {
    var target = normalizePath(location.pathname);
    if (target !== location.pathname) {
      history.replaceState({}, "", target);
    }
    render(target);
  })();
})();
