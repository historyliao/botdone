const form = document.querySelector("form"),
  origin = document.querySelector("#origin"),
  token = document.querySelector("#token"),
  error = document.querySelector("#error"),
  button = document.querySelector("button");
window.botdoneConnection
  .configuration()
  .then((value) => {
    origin.value = value;
  })
  .catch(() => {});
form.addEventListener("submit", async (event) => {
  event.preventDefault();
  error.textContent = "";
  button.disabled = true;
  button.textContent = "连接中…";
  try {
    await window.botdoneConnection.connect(origin.value, token.value);
    token.value = "";
  } catch (e) {
    error.textContent = e.message;
  } finally {
    button.disabled = false;
    button.textContent = "连接工作台";
  }
});
