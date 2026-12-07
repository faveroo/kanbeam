try {
  const preference = localStorage.getItem("kanbeam.theme");
  document.documentElement.dataset.theme = preference || (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
} catch { /* System colors remain usable when storage is disabled. */ }
