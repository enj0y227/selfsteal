(function () {
  "use strict";

  var form = document.getElementById("access-form");
  if (!form) return;

  function setFieldError(name, message) {
    var input = form.querySelector('[name="' + name + '"]');
    var error = form.querySelector('[data-error="' + name + '"]');
    if (error) error.textContent = message || "";
    var field = input ? input.closest(".field") : null;
    if (field) field.classList.toggle("has-error", !!message);
  }

  function setFormError(message) {
    var error = form.querySelector('[data-error="form"]');
    if (error) error.textContent = message || "";
  }

  function setLoading(isLoading) {
    var btn = form.querySelector(".btn");
    if (!btn) return;
    btn.disabled = isLoading;
    btn.querySelector(".btn__spinner").hidden = !isLoading;
    btn.querySelector(".btn__label").style.opacity = isLoading ? "0.6" : "1";
  }

  form.addEventListener("submit", function (event) {
    event.preventDefault();

    var surname = form.surname.value.trim();
    var code = form.code.value.trim();
    setFieldError("surname", "");
    setFieldError("code", "");
    setFormError("");

    var hasError = false;
    if (!surname) {
      setFieldError("surname", "Укажите фамилию молодожёнов.");
      hasError = true;
    }
    if (!code) {
      setFieldError("code", "Укажите код доступа.");
      hasError = true;
    }
    if (hasError) return;

    setLoading(true);
    setTimeout(function () {
      setLoading(false);
      setFormError("Доступ не подтверждён. Проверьте фамилию и код доступа или свяжитесь с вашим фотографом.");
    }, 700);
  });
})();
