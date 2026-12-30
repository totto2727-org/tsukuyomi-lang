(function () {
  "use strict";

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

  // ---- Landing showcase tabs (ARIA keyboard navigation + hidden="until-found") ----
  var tabsRoots = document.querySelectorAll("[data-tabs-root]");
  for (var tri = 0; tri < tabsRoots.length; tri += 1) {
    (function (root) {
      var tabButtons = Array.prototype.slice.call(root.querySelectorAll('[role="tab"]'));
      var tabPanels = Array.prototype.slice.call(root.querySelectorAll('[role="tabpanel"]'));
      if (tabButtons.length === 0 || tabPanels.length === 0) return;

      var activateTab = function (targetTab, shouldFocus) {
        var panelId = targetTab.getAttribute("data-tab-target") || "";
        for (var i = 0; i < tabButtons.length; i += 1) {
          var isSelected = tabButtons[i] === targetTab;
          tabButtons[i].setAttribute("aria-selected", isSelected ? "true" : "false");
          tabButtons[i].setAttribute("tabindex", isSelected ? "0" : "-1");
        }
        for (var j = 0; j < tabPanels.length; j += 1) {
          var panel = tabPanels[j];
          if (panel.id === panelId) {
            panel.removeAttribute("hidden");
            panel.setAttribute("tabindex", "0");
          } else {
            panel.setAttribute("hidden", "until-found");
            panel.removeAttribute("tabindex");
          }
        }
        if (shouldFocus) {
          targetTab.focus();
        }
      };

      var initialTab = tabButtons[0];
      for (var ii = 0; ii < tabButtons.length; ii += 1) {
        if (tabButtons[ii].getAttribute("aria-selected") === "true") {
          initialTab = tabButtons[ii];
          break;
        }
      }
      activateTab(initialTab, false);

      for (var ti = 0; ti < tabButtons.length; ti += 1) {
        (function (idx, btn) {
          btn.addEventListener("click", function () {
            activateTab(btn, false);
          });
          btn.addEventListener("keydown", function (ev) {
            var nextIdx = -1;
            if (ev.key === "ArrowRight") nextIdx = (idx + 1) % tabButtons.length;
            else if (ev.key === "ArrowLeft") nextIdx = (idx - 1 + tabButtons.length) % tabButtons.length;
            else if (ev.key === "Home") nextIdx = 0;
            else if (ev.key === "End") nextIdx = tabButtons.length - 1;
            if (nextIdx >= 0) {
              ev.preventDefault();
              activateTab(tabButtons[nextIdx], true);
            }
          });
        })(ti, tabButtons[ti]);
      }

      for (var pi = 0; pi < tabPanels.length; pi += 1) {
        (function (panel) {
          panel.addEventListener("beforematch", function () {
            var owner = root.querySelector('[data-tab-target="' + panel.id + '"]');
            if (owner) activateTab(owner, false);
          });
        })(tabPanels[pi]);
      }
    })(tabsRoots[tri]);
  }

  // ---- Unified client-side search (Guides + /api/, Wasm island scorer) ----
  var searchDialog = document.getElementById("search-dialog");
  var searchOpenBtn = document.getElementById("search-open");
  var searchCloseBtn = document.getElementById("search-close");
  var searchInput = document.getElementById("search-input");
  var searchResults = document.getElementById("search-results");
  var scopeButtons = searchDialog ? Array.prototype.slice.call(searchDialog.querySelectorAll("[data-search-scope]")) : [];
  var siteRoot = searchDialog ? searchDialog.dataset.siteRoot || "" : "";
  var activeLang = (searchDialog && searchDialog.dataset.lang) || document.documentElement.lang || "en";
  var emptyPrompt = (searchDialog && searchDialog.dataset.emptyPrompt) || "Type to search guides and std/ API symbols.";
  var noResultsText = (searchDialog && searchDialog.dataset.noResults) || "No matching guides or API symbols.";
  var activeScope = "all";
  var selectedResultIdx = -1;
  var searchData = null;
  var searchLoading = null;

  function loadSearchIndex() {
    if (searchData !== null) {
      return Promise.resolve(searchData);
    }
    if (searchLoading !== null) {
      return searchLoading;
    }
    searchLoading = fetch(siteRoot + "search-index.json")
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

  var wasmScore = null;
  if (searchDialog) {
    searchDialog.addEventListener("tky:ready", function (event) {
      if (event.detail && event.detail.module && event.detail.module.fn) {
        wasmScore = event.detail.module.fn.searchScore;
      }
      if (searchData && searchInput) renderSearchMatches(searchInput.value);
    });
  }

  function jsFallbackScore(q, name, pkg, signature, doc) {
    if (!q) return 0;
    if (name === q) return 100;
    if (name.indexOf(q) === 0) return 80;
    if (name.indexOf(q) !== -1) return 60;
    if (pkg.indexOf(q) !== -1) return 40;
    if (signature.indexOf(q) !== -1) return 25;
    if (doc.indexOf(q) !== -1) return 15;
    return 0;
  }

  function itemVisibleInScope(item) {
    var itemLang = String(item.lang || "");
    if (activeScope === "guide") {
      return item.kind === "guide" && itemLang === activeLang;
    }
    if (activeScope === "api") {
      return itemLang === "api";
    }
    return itemLang === activeLang || itemLang === "api";
  }

  function setActiveResult(idx) {
    if (!searchResults) return;
    var items = searchResults.querySelectorAll(".search-result-item");
    if (items.length === 0) {
      selectedResultIdx = -1;
      return;
    }
    selectedResultIdx = Math.max(0, Math.min(items.length - 1, idx));
    for (var i = 0; i < items.length; i += 1) {
      items[i].setAttribute("aria-selected", i === selectedResultIdx ? "true" : "false");
    }
    if (items[selectedResultIdx] && typeof items[selectedResultIdx].scrollIntoView === "function") {
      items[selectedResultIdx].scrollIntoView({ block: "nearest" });
    }
  }

  function renderSearchMatches(query) {
    if (!searchResults) return;
    var trimmed = query.trim().toLowerCase();
    selectedResultIdx = -1;
    if (!trimmed) {
      appendMessage(searchResults, emptyPrompt);
      return;
    }
    var items = searchData || [];
    var scored = [];
    for (var i = 0; i < items.length; i += 1) {
      var item = items[i];
      if (!itemVisibleInScope(item)) continue;
      var headings = Array.isArray(item.headings) ? item.headings.join(" ") : "";
      var name = String(item.name || item.title || "").toLowerCase();
      var pkg = String(item.pkg || item.section || "").toLowerCase();
      var sig = String(item.signature || "").toLowerCase();
      var doc = [item.doc || "", item.description || "", headings].join(" ").toLowerCase();
      var score = wasmScore
        ? Number(wasmScore(trimmed, name, pkg, sig, doc))
        : jsFallbackScore(trimmed, name, pkg, sig, doc);
      if (score > 0) {
        scored.push({ item: item, score: score });
      }
    }
    scored.sort(function (a, b) {
      if (b.score !== a.score) return b.score - a.score;
      var aGuide = a.item.kind === "guide" ? 0 : 1;
      var bGuide = b.item.kind === "guide" ? 0 : 1;
      return aGuide - bGuide;
    });
    if (scored.length === 0) {
      appendMessage(searchResults, noResultsText);
      return;
    }
    var limit = Math.min(scored.length, 40);
    var frag = document.createDocumentFragment();
    for (var j = 0; j < limit; j += 1) {
      var entry = scored[j].item;
      var link = document.createElement("a");
      link.className = "search-result-item";
      link.setAttribute("href", siteRoot + String(entry.url || ""));
      link.setAttribute("aria-selected", j === 0 ? "true" : "false");

      var meta = document.createElement("div");
      meta.className = "search-result-meta";

      var badge = document.createElement("span");
      badge.className = "search-result-kind";
      badge.textContent = String(entry.kind || "guide");

      var loc = document.createElement("span");
      loc.textContent = String(entry.pkg || entry.section || "");

      meta.appendChild(badge);
      meta.appendChild(loc);

      var title = document.createElement("div");
      title.className = "search-result-title";
      title.textContent = String(entry.name || entry.title || "");

      var desc = document.createElement("div");
      desc.className = "search-result-desc";
      desc.textContent = String(entry.signature || entry.description || entry.doc || "");

      link.appendChild(meta);
      link.appendChild(title);
      link.appendChild(desc);
      frag.appendChild(link);
    }
    searchResults.replaceChildren(frag);
    selectedResultIdx = 0;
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
    for (var si = 0; si < scopeButtons.length; si += 1) {
      (function (btn) {
        btn.addEventListener("click", function () {
          activeScope = btn.getAttribute("data-search-scope") || "all";
          for (var k = 0; k < scopeButtons.length; k += 1) {
            scopeButtons[k].setAttribute("aria-pressed", scopeButtons[k] === btn ? "true" : "false");
          }
          loadSearchIndex().then(function () {
            if (searchInput) renderSearchMatches(searchInput.value);
          });
        });
      })(scopeButtons[si]);
    }
    if (searchInput) {
      searchInput.addEventListener("input", function () {
        loadSearchIndex().then(function () {
          renderSearchMatches(searchInput.value);
        });
      });
      searchInput.addEventListener("keydown", function (ev) {
        var links = searchResults ? searchResults.querySelectorAll(".search-result-item") : [];
        if (ev.key === "ArrowDown" && links.length > 0) {
          ev.preventDefault();
          setActiveResult(selectedResultIdx + 1);
        } else if (ev.key === "ArrowUp" && links.length > 0) {
          ev.preventDefault();
          setActiveResult(selectedResultIdx - 1);
        } else if (ev.key === "Enter" && selectedResultIdx >= 0 && links[selectedResultIdx]) {
          ev.preventDefault();
          links[selectedResultIdx].click();
        }
      });
    }
    searchDialog.addEventListener("click", function (ev) {
      var rect = searchDialog.getBoundingClientRect();
      var outside =
        ev.clientX < rect.left ||
        ev.clientX > rect.right ||
        ev.clientY < rect.top ||
        ev.clientY > rect.bottom;
      if (ev.target === searchDialog && outside) {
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

  // ---- Locale-aware code block copy buttons ----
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
    } catch {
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
        var copyLabel = btn.getAttribute("data-copy-label") || "Copy";
        var copiedLabel = btn.getAttribute("data-copied-label") || "Copied";
        var done = function () {
          btn.textContent = copiedLabel;
          window.setTimeout(function () {
            btn.textContent = copyLabel;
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
