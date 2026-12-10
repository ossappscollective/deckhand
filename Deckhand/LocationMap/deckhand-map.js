// The map of Deckhand's Location tool. Swift drives it through `window.DeckhandMap` and hears back through the
// `deckhand` script message handler (see `post`). Swift owns the state: the page only draws it and reports what the user did.
(function () {
  "use strict";

  function post(message) {
    var handlers = window.webkit && window.webkit.messageHandlers;
    if (handlers && handlers.deckhand) handlers.deckhand.postMessage(message);
    else console.log("deckhand:", JSON.stringify(message));
  }

  window.addEventListener("error", function (event) { post({ type: "error", message: String(event.message || event.error) }); });
  window.addEventListener("unhandledrejection", function (event) { post({ type: "error", message: String(event.reason) }); });
  var consoleError = console.error;
  console.error = function () {
    consoleError.apply(console, arguments);
    post({ type: "error", message: Array.prototype.slice.call(arguments).map(String).join(" ") });
  };

  var STYLES = ["liberty", "bright", "positron"];
  var DEFAULT_VIEW = { lat: 48.8584, lon: 2.2945, zoom: 13 };
  var SVG_NS = "http://www.w3.org/2000/svg";

  // What the page shows. setState merges into it and draws it again.
  var state = { mode: "pin", pin: null, waypoints: [], path: null, traveled: 0, device: null, follow: false, style: "liberty", cursor: "" };
  var ready = false;
  var queue = [];
  var map;
  var pinMarker = null;
  var waypointMarkers = [];
  var deviceMarker = null;
  var deviceArrow = null;
  var viewTimer = null;
  var styleTimer = null;
  var loadedStyle = null;

  function styleURL(name) {
    return "https://tiles.openfreemap.org/styles/" + (STYLES.indexOf(name) >= 0 ? name : "liberty");
  }

  function whenReady(action) {
    if (ready) action(); else queue.push(action);
  }

  function flushQueue() {
    var pending = queue;
    queue = [];
    pending.forEach(function (action) {
      try { action(); } catch (error) { post({ type: "error", message: String(error) }); }
    });
  }

  // MARK: Elements

  function pinElement() {
    var element = document.createElement("div");
    element.classList.add("dh-pin");
    element.innerHTML = '<svg xmlns="' + SVG_NS + '" viewBox="0 0 26 34" width="26" height="34">' +
      '<path d="M13 1C6.4 1 1.5 6 1.5 12.4c0 8.4 11.5 20 11.5 20s11.5-11.6 11.5-20C24.5 6 19.6 1 13 1z" fill="#e5392f" stroke="#fff" stroke-width="2"/>' +
      '<circle cx="13" cy="12.5" r="4.2" fill="#fff"/></svg>';
    return element;
  }

  function deviceElement() {
    var element = document.createElement("div");
    element.classList.add("dh-device");
    element.innerHTML = '<svg xmlns="' + SVG_NS + '" viewBox="0 0 48 48" width="48" height="48">' +
      '<circle class="halo" cx="24" cy="24" r="22" fill="#2f7bff" fill-opacity=".35"/>' +
      '<path d="M24 1 L36 20 L24 15 L12 20 Z" fill="#2f7bff" stroke="#fff" stroke-width="2" stroke-linejoin="round"/>' +
      '<circle cx="24" cy="24" r="8" fill="#2f7bff" stroke="#fff" stroke-width="3"/></svg>';
    return element;
  }

  function waypointElement(index) {
    var element = document.createElement("div");
    element.classList.add("dh-wp");
    // a click on a marker is not a click on the map; a double click or a right click removes the waypoint
    element.addEventListener("click", function (event) { event.stopPropagation(); });
    element.addEventListener("dblclick", function (event) {
      event.stopPropagation();
      event.preventDefault();
      post({ type: "waypointRemoved", index: waypointMarkers.indexOf(element._marker) });
    });
    element.addEventListener("contextmenu", function (event) {
      event.stopPropagation();
      event.preventDefault();
      post({ type: "waypointRemoved", index: waypointMarkers.indexOf(element._marker) });
    });
    return element;
  }

  function lngLat(point) { return [point.lon, point.lat]; }

  function sameLngLat(marker, point) {
    var current = marker.getLngLat();
    return Math.abs(current.lng - point.lon) < 1e-9 && Math.abs(current.lat - point.lat) < 1e-9;
  }

  // MARK: Drawing

  var EMPTY = { type: "FeatureCollection", features: [] };

  function line(coordinates) {
    return coordinates.length < 2 ? EMPTY : { type: "Feature", properties: {}, geometry: { type: "LineString", coordinates: coordinates } };
  }

  function addLayers() {
    map.addSource("route", { type: "geojson", data: EMPTY });
    map.addSource("traveled", { type: "geojson", data: EMPTY });
    var round = { "line-cap": "round", "line-join": "round" };
    map.addLayer({ id: "route-casing", type: "line", source: "route", layout: round,
                   paint: { "line-color": "#ffffff", "line-width": 8, "line-opacity": 0.9 } });
    map.addLayer({ id: "route-line", type: "line", source: "route", layout: round,
                   paint: { "line-color": "#2f7bff", "line-width": 5 } });
    map.addLayer({ id: "traveled-line", type: "line", source: "traveled", layout: round,
                   paint: { "line-color": "#8a8f98", "line-width": 5 } });
  }

  function drawPath() {
    var path = state.path || [];
    var driven = Math.max(0, Math.min(Math.floor(state.traveled || 0), path.length));
    var source = map.getSource("route");
    if (source) source.setData(line(path));
    var traveled = map.getSource("traveled");
    if (traveled) {
      // the driven part ends at the device, not at the last point it passed: a route of few points would show nothing driven
      var behind = path.slice(0, driven);
      if (state.device && driven > 0) behind.push([state.device.lon, state.device.lat]);
      traveled.setData(behind.length >= 2 ? line(behind) : EMPTY);
    }
  }

  function drawPin() {
    if (!state.pin) {
      if (pinMarker) { pinMarker.remove(); pinMarker = null; }
      return;
    }
    if (!pinMarker) {
      pinMarker = new maplibregl.Marker({ element: pinElement(), anchor: "bottom", draggable: true });
      pinMarker.setLngLat(lngLat(state.pin)).addTo(map);
      pinMarker.on("dragend", function () {
        var at = pinMarker.getLngLat();
        state.pin = { lat: at.lat, lon: at.lng };
        post({ type: "pinMoved", lat: at.lat, lon: at.lng });
      });
      pinMarker.getElement().addEventListener("click", function (event) { event.stopPropagation(); });
    } else if (!sameLngLat(pinMarker, state.pin)) {
      pinMarker.setLngLat(lngLat(state.pin));
    }
  }

  function drawWaypoints() {
    var points = state.waypoints || [];
    while (waypointMarkers.length > points.length) waypointMarkers.pop().remove();
    points.forEach(function (point, index) {
      var marker = waypointMarkers[index];
      if (!marker) {
        marker = new maplibregl.Marker({ element: waypointElement(index), anchor: "center", draggable: true });
        marker.getElement()._marker = marker;
        marker.setLngLat(lngLat(point)).addTo(map);
        marker.on("dragend", function () {
          var at = marker.getLngLat();
          state.waypoints[waypointMarkers.indexOf(marker)] = { lat: at.lat, lon: at.lng };
          post({ type: "waypointMoved", index: waypointMarkers.indexOf(marker), lat: at.lat, lon: at.lng });
        });
        waypointMarkers[index] = marker;
      } else if (!sameLngLat(marker, point)) {
        marker.setLngLat(lngLat(point));
      }
      var element = marker.getElement();
      var isStart = index === 0;
      var isEnd = index === points.length - 1 && points.length > 1;
      // the marker's own class stays: it is what positions the element
      element.classList.toggle("start", isStart);
      element.classList.toggle("end", isEnd);
      element.textContent = isStart ? "A" : isEnd ? "" : String(index + 1);
      element.style.zIndex = String(10 + index);
    });
  }

  function drawDevice() {
    if (!state.device) {
      if (deviceMarker) { deviceMarker.remove(); deviceMarker = null; }
      return;
    }
    if (!deviceMarker) {
      deviceMarker = new maplibregl.Marker({ element: deviceElement(), anchor: "center", rotationAlignment: "map", pitchAlignment: "map" });
      deviceMarker.setLngLat(lngLat(state.device)).addTo(map);
      // above the waypoints and the pin
      deviceMarker.getElement().style.zIndex = "1000";
    } else {
      deviceMarker.setLngLat(lngLat(state.device));
    }
    deviceMarker.setRotation(state.device.bearing || 0);
  }

  function render() {
    if (!ready) return;
    drawPath();
    drawPin();
    drawWaypoints();
    drawDevice();
    map.getCanvas().style.cursor = state.cursor || "";
  }

  // MARK: Style

  function installStyle() {
    var name = state.style;
    loadedStyle = name;
    ready = false;
    map.setStyle(styleURL(name), { diff: false });
  }

  var firstLoad = true;

  function onStyleLoad() {
    addLayers();
    ready = true;
    render();
    flushQueue();
    if (firstLoad) {
      firstLoad = false;
      post({ type: "ready" });
    }
    // a style asked for while this one loaded
    if (state.style !== loadedStyle) scheduleStyle();
  }

  function scheduleStyle() {
    clearTimeout(styleTimer);
    styleTimer = setTimeout(function () { if (state.style !== loadedStyle) installStyle(); }, 150);
  }

  // MARK: API

  window.DeckhandMap = {
    setState: function (partial) {
      var styleChanged = partial.style !== undefined && partial.style !== state.style;
      Object.keys(partial).forEach(function (key) { state[key] = partial[key]; });
      if (styleChanged) scheduleStyle();
      render();
      if (state.follow && state.device && ready && ("device" in partial || "follow" in partial)) {
        map.easeTo({ center: lngLat(state.device), duration: 500, essential: true });
      }
    },
    flyTo: function (lat, lon, zoom) {
      whenReady(function () {
        var options = { center: [lon, lat], essential: true };
        if (typeof zoom === "number") options.zoom = zoom;
        map.flyTo(options);
      });
    },
    jumpTo: function (lat, lon, zoom) {
      whenReady(function () {
        var options = { center: [lon, lat] };
        if (typeof zoom === "number") options.zoom = zoom;
        map.jumpTo(options);
      });
    },
    fitBounds: function (coordinates, padding) {
      whenReady(function () {
        if (!coordinates || coordinates.length === 0) return;
        var bounds = new maplibregl.LngLatBounds(coordinates[0], coordinates[0]);
        coordinates.forEach(function (coordinate) { bounds.extend(coordinate); });
        map.fitBounds(bounds, { padding: typeof padding === "number" ? padding : 40, maxZoom: 17, duration: 600, essential: true });
      });
    },
    zoomBy: function (delta) {
      whenReady(function () { map.easeTo({ zoom: map.getZoom() + delta, duration: 250 }); });
    },
    // for tests and for Swift to ask where the camera is
    view: function () {
      var center = map.getCenter();
      return { lat: center.lat, lon: center.lng, zoom: map.getZoom(), bearing: map.getBearing() };
    }
  };

  // MARK: Start

  map = new maplibregl.Map({
    container: "map",
    style: styleURL(state.style),
    center: [DEFAULT_VIEW.lon, DEFAULT_VIEW.lat],
    zoom: DEFAULT_VIEW.zoom,
    attributionControl: false,
    doubleClickZoom: false,
    dragRotate: true,
    maxPitch: 0,
    pitchWithRotate: false
  });
  loadedStyle = state.style;
  map.touchPitch && map.touchPitch.disable();
  map.addControl(new maplibregl.AttributionControl({ compact: true }), "bottom-right");
  map.addControl(new maplibregl.NavigationControl({ showCompass: true, showZoom: true, visualizePitch: false }), "bottom-right");
  map.addControl(new maplibregl.ScaleControl({ maxWidth: 100 }), "bottom-left");

  map.on("style.load", onStyleLoad);

  map.on("click", function (event) {
    post({ type: "click", lat: event.lngLat.lat, lon: event.lngLat.lng });
  });

  map.on("dragstart", function (event) {
    // only a hand on the map: the camera easing to the device has no original event
    if (event.originalEvent && state.follow) {
      state.follow = false;
      post({ type: "followBroken" });
    }
  });

  map.on("moveend", function () {
    clearTimeout(viewTimer);
    viewTimer = setTimeout(function () {
      var center = map.getCenter();
      post({ type: "viewChanged", lat: center.lat, lon: center.lng, zoom: map.getZoom() });
    }, 400);
  });

  map.on("error", function (event) {
    var error = event && event.error;
    post({ type: "error", message: "map: " + (error && error.message ? error.message : String(error)) });
  });
})();
