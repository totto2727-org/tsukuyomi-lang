(function () {
  "use strict";

  var THEME_KEY = "tky-theme";
  var colorSchemeQuery = window.matchMedia("(prefers-color-scheme: dark)");
  var colorSchemeMeta = document.querySelector('meta[name="color-scheme"]');
  var themeToggleBtn = document.getElementById("theme-toggle");

  function getStoredTheme() {
    try {
      var val = localStorage.getItem(THEME_KEY);
      return val === "dark" || val === "light" ? val : null;
    } catch (_err) {
      return null;
    }
  }

  function setStoredTheme(value) {
    try {
      if (value === null) {
        localStorage.removeItem(THEME_KEY);
      } else {
        localStorage.setItem(THEME_KEY, value);
      }
    } catch (_err) {
      // Storage may be blocked; apply theme to the live DOM regardless.
    }
  }

  function systemScheme() {
    return colorSchemeQuery.matches ? "dark" : "light";
  }

  function applyTheme(stored) {
    var root = document.documentElement;
    if (stored === "dark" || stored === "light") {
      root.setAttribute("data-theme", stored);
      if (colorSchemeMeta) {
        colorSchemeMeta.content = stored;
      }
    } else {
      root.removeAttribute("data-theme");
      if (colorSchemeMeta) {
        colorSchemeMeta.content = "light dark";
      }
    }
    var effective = stored || systemScheme();
    if (themeToggleBtn) {
      var label = effective === "dark" ? "ライトテーマに切り替え" : "ダークテーマに切り替え";
      themeToggleBtn.setAttribute("aria-label", label);
      themeToggleBtn.setAttribute("aria-pressed", effective === "dark" ? "true" : "false");
    }
  }

  applyTheme(getStoredTheme());

  if (themeToggleBtn) {
    themeToggleBtn.addEventListener("click", function () {
      var current = getStoredTheme() || systemScheme();
      var target = current === "dark" ? "light" : "dark";
      var nextStored = target === systemScheme() ? null : target;
      setStoredTheme(nextStored);
      applyTheme(nextStored);
    });
  }

  if (typeof colorSchemeQuery.addEventListener === "function") {
    colorSchemeQuery.addEventListener("change", function () {
      applyTheme(getStoredTheme());
    });
  }

  window.addEventListener("storage", function (ev) {
    if (ev.key === THEME_KEY || ev.key === null) {
      applyTheme(getStoredTheme());
    }
  });

  // ---- Mobile navigation drawer (<dialog> + scroll-snap) ----
  var drawer = document.getElementById("mobile-drawer");
  var drawerOpenBtn = document.getElementById("drawer-open");
  var drawerCloseBtn = document.getElementById("drawer-close");

  if (drawer && drawerOpenBtn && drawerCloseBtn) {
    var scroller = drawer.querySelector(".docs-drawer-scroller");
    var sheet = drawer.querySelector(".docs-drawer-sheet");

    var openDrawer = async function () {
      drawer.showModal();
      if (scroller && !(window.CSS && CSS.supports("scroll-initial-target", "nearest"))) {
        scroller.scrollTo({ left: scroller.offsetWidth, behavior: "instant" });
        await new Promise(function (resolve) {
          requestAnimationFrame(function () {
            requestAnimationFrame(resolve);
          });
        });
      }
      if (scroller) {
        scroller.scrollTo({ left: 0, behavior: "auto" });
      }
    };

    var closeDrawer = function () {
      if (scroller) {
        scroller.scrollTo({ left: scroller.offsetWidth, behavior: "auto" });
      } else {
        drawer.close();
      }
    };

    if (scroller && sheet) {
      if (!(window.CSS && CSS.supports("animation-timeline: scroll()"))) {
        scroller.addEventListener("scroll", function () {
          var width = sheet.offsetWidth || 1;
          var ratio = Math.max(0, Math.min(1, 1 - scroller.scrollLeft / width));
          drawer.style.setProperty("--drawer-backdrop", String(ratio));
        });
      }

      var threshold = 1 / Math.max(1, window.innerWidth);
      var drawerObserver = new IntersectionObserver(
        function (entries) {
          var entry = entries[entries.length - 1];
          if (!entry) return;
          if (entry.intersectionRatio < threshold && drawer.open) {
            drawer.close();
            drawerOpenBtn.setAttribute("aria-expanded", "false");
          } else if (entry.intersectionRatio >= 0.99) {
            drawerOpenBtn.setAttribute("aria-expanded", "true");
          }
        },
        { root: drawer, threshold: [threshold, 1] }
      );
      drawerObserver.observe(sheet);

      drawer.addEventListener("click", function (ev) {
        if (!sheet.contains(ev.target)) {
          closeDrawer();
        }
      });

      var drawerLinks = sheet.querySelectorAll("a");
      for (var li = 0; li < drawerLinks.length; li += 1) {
        drawerLinks[li].addEventListener("click", function () {
          closeDrawer();
        });
      }
    }

    drawerOpenBtn.addEventListener("click", function () {
      openDrawer();
    });
    drawerCloseBtn.addEventListener("click", function () {
      closeDrawer();
    });
    drawer.addEventListener("cancel", function (ev) {
      if (ev.cancelable) {
        ev.preventDefault();
        closeDrawer();
      }
    });
  }

  // ---- Instant client-side search ----
  var searchDialog = document.getElementById("search-dialog");
  var searchOpenBtn = document.getElementById("search-open");
  var searchCloseBtn = document.getElementById("search-close");
  var searchInput = document.getElementById("search-input");
  var searchResults = document.getElementById("search-results");
  var searchData = null;
  var searchLoading = null;

  function loadSearchIndex() {
    if (searchData !== null) {
      return Promise.resolve(searchData);
    }
    if (searchLoading !== null) {
      return searchLoading;
    }
    searchLoading = fetch("search-index.json")
      .then(function (res) {
        if (!res.ok) {
          throw new Error("search index load failed");
        }
        return res.json();
      })
      .then(function (items) {
        searchData = Array.isArray(items) ? items : [];
        return searchData;
      })
      .catch(function () {
        searchLoading = null;
        return [];
      });
    return searchLoading;
  }

  function appendMessage(container, text) {
    var msg = document.createElement("p");
    msg.className = "search-empty";
    msg.textContent = text;
    container.replaceChildren(msg);
  }

  function renderSearchMatches(query) {
    if (!searchResults) return;
    var trimmed = query.trim().toLowerCase();
    if (!trimmed) {
      appendMessage(searchResults, "キーワードを入力すると一致するページを表示します。");
      return;
    }
    var items = searchData || [];
    var matches = [];
    for (var i = 0; i < items.length; i += 1) {
      var item = items[i];
      var headings = Array.isArray(item.headings) ? item.headings.join(" ") : "";
      var haystack = [item.title, item.section, item.description, headings, item.body]
        .join(" ")
        .toLowerCase();
      if (haystack.indexOf(trimmed) !== -1) {
        matches.push(item);
      }
    }
    if (matches.length === 0) {
      appendMessage(searchResults, "一致するページが見つかりませんでした。");
      return;
    }
    var frag = document.createDocumentFragment();
    for (var j = 0; j < matches.length; j += 1) {
      var entry = matches[j];
      var link = document.createElement("a");
      link.className = "search-result-item";
      link.setAttribute("href", String(entry.url || ""));

      var meta = document.createElement("div");
      meta.className = "search-result-meta";
      meta.textContent = String(entry.section || "");

      var title = document.createElement("div");
      title.className = "search-result-title";
      title.textContent = String(entry.title || "");

      var desc = document.createElement("div");
      desc.className = "search-result-desc";
      desc.textContent = String(entry.excerpt || entry.description || "");

      link.appendChild(meta);
      link.appendChild(title);
      link.appendChild(desc);
      frag.appendChild(link);
    }
    searchResults.replaceChildren(frag);
  }

  function openSearch() {
    if (!searchDialog) return;
    if (!searchDialog.open) {
      searchDialog.showModal();
    }
    if (searchInput) {
      searchInput.focus();
      searchInput.select();
    }
    loadSearchIndex().then(function () {
      if (searchInput) {
        renderSearchMatches(searchInput.value);
      }
    });
  }

  if (searchDialog && searchOpenBtn) {
    searchOpenBtn.addEventListener("click", openSearch);
    if (searchCloseBtn) {
      searchCloseBtn.addEventListener("click", function () {
        searchDialog.close();
      });
    }
    if (searchInput) {
      searchInput.addEventListener("input", function () {
        loadSearchIndex().then(function () {
          renderSearchMatches(searchInput.value);
        });
      });
    }
    searchDialog.addEventListener("click", function (ev) {
      if (ev.target === searchDialog) {
        searchDialog.close();
      }
    });
  }

  document.addEventListener("keydown", function (ev) {
    var tag = ev.target && ev.target.tagName ? ev.target.tagName.toLowerCase() : "";
    var typing = tag === "input" || tag === "textarea" || tag === "select";
    if ((ev.key === "k" || ev.key === "K") && (ev.metaKey || ev.ctrlKey)) {
      ev.preventDefault();
      openSearch();
    } else if (ev.key === "/" && !typing && (!searchDialog || !searchDialog.open)) {
      ev.preventDefault();
      openSearch();
    }
  });

  // ---- Code block copy buttons ----
  var copyButtons = document.querySelectorAll("[data-copy-code]");
  function copyTextFallback(text) {
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    try {
      document.execCommand("copy");
    } catch (_err) {
      // Ignore clipboard failures in restricted contexts.
    }
    document.body.removeChild(ta);
  }

  for (var ci = 0; ci < copyButtons.length; ci += 1) {
    (function (btn) {
      btn.addEventListener("click", function () {
        var block = btn.closest(".code-block");
        var codeEl = block ? block.querySelector("pre code") : null;
        var text = codeEl ? codeEl.textContent || "" : "";
        var done = function () {
          btn.textContent = "コピー済み";
          window.setTimeout(function () {
            btn.textContent = "コピー";
          }, 1500);
        };
        if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
          navigator.clipboard.writeText(text).then(done, function () {
            copyTextFallback(text);
            done();
          });
        } else {
          copyTextFallback(text);
          done();
        }
      });
    })(copyButtons[ci]);
  }

  // ---- Right TOC scrollspy ----
  var tocLinks = document.querySelectorAll(".docs-toc a[href^='#']");
  if (tocLinks.length > 0 && typeof IntersectionObserver === "function") {
    var tocById = {};
    var targets = [];
    for (var ti = 0; ti < tocLinks.length; ti += 1) {
      var href = tocLinks[ti].getAttribute("href") || "";
      var id = href.slice(1);
      if (!id) continue;
      tocById[id] = tocLinks[ti];
      var heading = document.getElementById(id);
      if (heading) {
        targets.push(heading);
      }
    }
    var setActiveToc = function (activeId) {
      for (var k = 0; k < tocLinks.length; k += 1) {
        tocLinks[k].removeAttribute("aria-current");
      }
      if (activeId && tocById[activeId]) {
        tocById[activeId].setAttribute("aria-current", "location");
      }
    };
    var tocObserver = new IntersectionObserver(
      function (entries) {
        for (var ei = 0; ei < entries.length; ei += 1) {
          if (entries[ei].isIntersecting) {
            setActiveToc(entries[ei].target.id);
            break;
          }
        }
      },
      { rootMargin: "0px 0px -72% 0px", threshold: 0.1 }
    );
    for (var hi = 0; hi < targets.length; hi += 1) {
      tocObserver.observe(targets[hi]);
    }
  }
})();
