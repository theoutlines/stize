part of '../home_map_screen.dart';

// Levels of the sheet / panel: open a stop, My stops, Settings, Feedback or
// the guide over Nearby, go back, close them all, and the sheet's height.

extension _MapLevels on _HomeMapScreenState {
  /// The menu's "My stops": open the saved stops as a level (desktop panel /
  /// mobile sheet), on top of whatever is open, so back returns there.
  void _openMyStopsLevel() {
    _expandPanelIfCollapsed();
    _levels.open(const MyStopsLevel());
    _setState(() {});
    _raiseSheetToHalf();
  }

  /// Pushes a non-stop level (Settings, Feedback) onto the one sheet/panel.
  void _pushLevel(SheetLevel level) {
    _expandPanelIfCollapsed();
    _levels.open(level);
    _setState(() {});
    _raiseSheetToHalf();
  }

  /// The menu's "Coverage": a level whose map is the transit heat. On mobile
  /// the sheet drops to its low detent so the city stays in view.
  void _openCoverageLevel() {
    _expandPanelIfCollapsed();
    _levels.open(const CoverageLevel());
    _setState(() {});
    if (_panelActive) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_sheetCtl.isAttached) return;
      // Just tall enough for the title, the chips and the key (owner,
      // 2026-11-28: the peek detent left empty space under them), but not
      // below the swipe-to-close line (peek − 0.1).
      final h = _bodyHeight ?? MediaQuery.sizeOf(context).height;
      final px = 150 + MediaQuery.paddingOf(context).bottom;
      _sheetCtl.animateTo(
        (px / h).clamp(kSheetPeek - 0.08, kSheetPeek),
        duration: StizeMotion.slow,
        curve: StizeMotion.smoothOut,
      );
    });
  }

  /// Opens a page of the Belgrade guide as the next level.
  void _openGuideLevel(GuidePage page) {
    _expandPanelIfCollapsed();
    _levels.open(GuideLevel(page));
    _setState(() => _guideSeen = true);
    _raiseSheetToHalf();
    markGuideOpened();
  }

  /// On mobile, a newly opened level shows at least at the half detent (from
  /// peek the board would barely be visible); a taller sheet keeps its height.
  void _raiseSheetToHalf() {
    if (_panelActive) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_sheetCtl.isAttached) return;
      if (_sheetCtl.size < kSheetHalf - 0.01) {
        _sheetCtl.animateTo(
          kSheetHalf,
          duration: StizeMotion.slow,
          curve: StizeMotion.smoothOut,
        );
      }
    });
  }

  /// Back one level: the level below shows again (its stop context and camera
  /// restored), or Nearby when the chain is empty.
  void _popLevel() {
    if (_levels.isEmpty) return;
    final popped = _levels.pop();
    if (popped is StopLevel && _onDemand && _stopContextId == popped.id) {
      _exitStopContext();
    }
    final top = _levels.top;
    if (top is StopLevel) {
      if (_onDemand) _enterStopContext(top.id);
      _bringStopIntoView(top.id, null);
      ref.read(openStopNameProvider.notifier).state = top.name;
    } else {
      ref.read(openStopNameProvider.notifier).state = null;
      if (top == null) _restorePreStopCamera();
    }
    _setState(() {});
  }

  /// Close every level (the × on the first level, or a swipe below peek):
  /// back to Nearby, camera where the user was before the first stop.
  void _closeAllLevels() {
    final top = _levels.top;
    if (top is StopLevel && _onDemand && _stopContextId == top.id) {
      _exitStopContext();
    }
    _levels.clear();
    ref.read(openStopNameProvider.notifier).state = null;
    _restorePreStopCamera();
    _setState(() {});
  }

  /// Mobile sheet height feed: the geometry owner gets it as before; dragging
  /// an open level below the peek detent closes all levels (swipe-to-close) and
  /// the sheet settles back at peek showing Nearby.
  void _onMobileSheetHeight(double px) {
    _setMobileSheetPx(px);
    final h = MediaQuery.sizeOf(context).height;
    if (h <= 0) return;
    final following = _selectedVehicleKey != null;
    final hasLevel = _levels.isNotEmpty || following;
    if (hasLevel && px / h < kSheetPeek - 0.1) {
      if (following) {
        _closeVehicleContext();
        return;
      }
      _closeAllLevels();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_sheetCtl.isAttached) return;
        _sheetCtl.animateTo(
          kSheetPeek,
          duration: StizeMotion.slow,
          curve: StizeMotion.smoothOut,
        );
      });
    }
  }

  /// Ease the camera back to where it sat before the stop sheet panned it up —
  /// symmetric to the open (same glide), and resetting the sheet's bottom padding
  /// so it doesn't land offset.
  void _restorePreStopCamera() {
    final center = _preStopCameraCenter;
    if (center != null) {
      _camEase(center, zoom: _preStopCameraZoom);
    }
    _preStopCameraCenter = null;
    _preStopCameraZoom = null;
  }

  /// The grey veil over the basemap while Coverage is open: the city keeps
  /// its shape but gives up its colours, so the routes are the only colour
  /// on screen. Under our own layers.
  Future<void> _syncCoverageVeil() async {
    final style = _style;
    if (style == null || !mounted) return;
    final dark = Theme.of(context).brightness == Brightness.dark;
    if (_cov.veil) {
      try {
        await style.removeLayer(coverageVeilId);
      } catch (_) {}
      _cov.veil = false;
    }
    if (!_cov.mode) return;
    try {
      await style.addLayer(
        coverageVeil(dark: dark),
        belowLayerId: _LayerIds.rails,
      );
      _cov.veil = true;
    } catch (_) {}
  }

  /// Coverage's route lines for the picked types: (re)added over the veil and
  /// under our own layers; removed when Coverage closes. Layers are swapped,
  /// not restyled (the style controller has no setFilter); the source stays.
  Future<void> _syncCoverageRoutes() async {
    final style = _style;
    if (style == null || !mounted) return;
    final dark = Theme.of(context).brightness == Brightness.dark;
    for (final id in _cov.routeLayers.toList()) {
      try {
        await style.removeLayer(id);
      } catch (_) {}
      _cov.routeLayers.remove(id);
    }
    if (!_cov.mode) return;
    final CoverageTraces traces;
    try {
      traces = await ref.read(coverageTracesProvider.future);
    } catch (_) {
      return; // no data: Coverage shows just the veiled map
    }
    if (!mounted || !_cov.mode || !identical(style, _style)) return;
    final picked = ref.read(coverageTypesProvider);
    if (_cov.routesSource) {
      // The flow sums only the picked types, so a filter change re-sums it.
      try {
        await style.updateGeoJsonSource(
          id: coverageFlowSourceId,
          data: traces.toFlowGeoJson(types: picked),
        );
      } catch (_) {}
    }
    if (!_cov.routesSource) {
      for (final src in [
        GeoJsonSource(id: coverageRoutesSourceId, data: traces.toGeoJson()),
        GeoJsonSource(
          id: coverageFlowSourceId,
          data: traces.toFlowGeoJson(types: picked),
        ),
      ]) {
        try {
          await style.addSource(src);
        } catch (_) {
          // Already there.
        }
      }
      _cov.routesSource = true;
    }
    // The glow where routes bunch up, under the lines.
    try {
      final glow = coverageFlowLayer(dark: dark);
      await style.addLayer(glow, belowLayerId: _LayerIds.rails);
      _cov.routeLayers.add(glow.id);
    } catch (_) {}
    // On the light map the flow lines are the routes (coloured by trips).
    for (final type in dark ? coverageRouteTypes : const <String>[]) {
      if (picked.isNotEmpty && !picked.contains(type)) continue;
      for (final layer in [
        coverageRouteGlowLayer(type: type, dark: dark),
        coverageRouteLayer(type: type, dark: dark),
      ]) {
        try {
          await style.addLayer(layer, belowLayerId: _LayerIds.rails);
          _cov.routeLayers.add(layer.id);
        } catch (_) {}
      }
    }
  }
}
