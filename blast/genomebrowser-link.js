// Send the BLAST "Genome Browser" link to the genome browser page of the site
// that embeds this page.
//
// The portal serves SequenceServer at /blast/ as a normal top-level page, so
// the link keeps pointing at the portal's /jbrowse/. The species deployment
// proxies /blast/ on its own origin and embeds it in an iframe, so there the
// direct parent is the species /blast page. A click then navigates that page
// to /genomebrowser instead of opening the portal's JBrowse in a new tab.
//
// links_jbrowse2.rb marks the link with the "jbrowse-link" class. The original
// portal URL stays in the markup as the fallback when this script is blocked
// or fails to load.
(function () {
  "use strict";

  var LINK_CLASS = "jbrowse-link";

  // Query parameters understood by the species /genomebrowser page. The
  // ad-hoc BLAST hit track travels in sessionTracks. `config` is omitted: the
  // species page builds its own cache-busted config URL.
  var PARAMS = ["assembly", "loc", "tracks", "tracklist", "sessionTracks"];

  // Origin of the page that embeds this one, or null when this page is
  // top-level (the portal) or framed by another origin.
  function parentOrigin() {
    if (window.self === window.parent) return null;

    try {
      return window.parent.location.origin;
    } catch (err) {
      // Cross-origin embed: cannot read or navigate the parent.
      return null;
    }
  }

  // Translate the portal's /jbrowse/ URL into the species /genomebrowser page.
  function genomeBrowserUrl(href, origin) {
    var portalUrl;
    try {
      portalUrl = new URL(href, window.location.href);
    } catch (err) {
      return null;
    }
    if (!/\/jbrowse\/?$/.test(portalUrl.pathname)) return null;

    var url = new URL("/genomebrowser", origin);
    PARAMS.forEach(function (name) {
      var value = portalUrl.searchParams.get(name);
      if (value !== null) url.searchParams.set(name, value);
    });
    return url.href;
  }

  document.addEventListener(
    "click",
    function (event) {
      var target = event.target;
      var link =
        target && target.closest && target.closest("a." + LINK_CLASS);
      if (!link) return;

      var origin = parentOrigin();
      if (!origin) return;

      var url = genomeBrowserUrl(link.href, origin);
      if (!url) return;

      // Keep everything in the current tab: stop the anchor's target="_blank"
      // and navigate the species page instead.
      event.preventDefault();
      window.parent.location.assign(url);
    },
    true
  );
})();
