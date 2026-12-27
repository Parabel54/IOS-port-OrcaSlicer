"""Orca API subset for the bundled Stamp, Dock Panel, Inset, Fuzzy Slices and Twistify plugins.

Only reviewed modules inside the application bundle are on the search path.
This implements registration and dispatch. It is not a Python sandbox.
"""
import json
from types import SimpleNamespace

_registered = []
_script_capabilities = []
_packages = []
_BLOCK_SIZE = 64 * 1024
_dock_capability = None
_panel = None
_next_panel_id = 1
_dock_request = None


class base:
    pass


def plugin(package):
    if not issubclass(package, base):
        raise TypeError("Expected an Orca plugin package")
    instance = package()
    instance.register_capabilities()
    _packages.append(instance)
    return package


class ExecutionResult:
    def __init__(self, ok, message):
        self.ok = ok
        self.message = message

    @classmethod
    def success(cls, message=""):
        return cls(True, message)

    @classmethod
    def error(cls, message):
        return cls(False, message)


class _Pipeline:
    def get_config(self):
        return self._configuration


class _Step:
    posSlice = "posSlice"
    psGCodePostProcess = "psGCodePostProcess"


class _Script:
    pass


slicing = SimpleNamespace(SlicingPipelineCapabilityBase=_Pipeline, Step=_Step)
script = SimpleNamespace(ScriptPluginCapabilityBase=_Script)


def register_capability(capability):
    if issubclass(capability, _Pipeline):
        _registered.append(capability)
    elif issubclass(capability, _Script):
        _script_capabilities.append(capability)
    else:
        raise TypeError("Unsupported bundled plugin capability")


def _require_success(result):
    if not isinstance(result, ExecutionResult) or not result.ok:
        raise RuntimeError(getattr(result, "message", "Plugin failed"))


class _ModelObject:
    def __init__(self, record):
        if not isinstance(record, dict):
            raise TypeError("Invalid plate object")
        self.name = record.get("name")
        self._volumes = record.get("volumes")
        self._instances = record.get("instances")
        if not isinstance(self.name, str) or any(
            type(count) is not int or count < 0 for count in (self._volumes, self._instances)
        ):
            raise TypeError("Invalid plate object")

    def volume_count(self):
        return self._volumes

    def instance_count(self):
        return self._instances


class _Plate:
    def __init__(self, records):
        if not isinstance(records, list):
            raise TypeError("Expected an object list for the current plate")
        self._objects = tuple(_ModelObject(record) for record in records)

    def objects(self):
        return self._objects


class _DockRequest:
    def __init__(self, objects):
        self.plate = _Plate(objects)
        self.messages = []


class _DockPanel:
    def __init__(self, panel_id, page, on_message, on_close):
        self.id = panel_id
        self.page = page
        self.visible = True
        self.on_message = on_message
        self.on_close = on_close

    def is_open(self):
        return _panel is self

    def show(self):
        if self.is_open():
            self.visible = True

    def hide(self):
        if self.is_open():
            self.visible = False

    def close(self):
        global _panel
        if self.is_open():
            _panel = None
            self.visible = False
            if self.on_close is not None:
                self.on_close()

    def post(self, message):
        if self.is_open():
            _dock_request.messages.append(message)


def _create_dock_panel(html, title="OrcaSlicer", width=320, height=480,
                       on_message=None, on_close=None, dock="right"):
    global _panel, _next_panel_id
    if _panel is not None:
        raise RuntimeError("A bundled dock panel is already open")
    page = dict(html=html, title=title, width=width, height=height, dock=dock)
    _panel = _DockPanel(_next_panel_id, page, on_message, on_close)
    _next_panel_id += 1
    return _panel


def _current_model():
    if _dock_request is None:
        raise RuntimeError("No plate model is available")
    return _dock_request.plate


host = SimpleNamespace(model=_current_model, ui=SimpleNamespace(create_dock_panel=_create_dock_panel))


def _open_dock_panel():
    global _dock_capability
    if _dock_capability is None:
        from orca_dock_panel_plugin_any import DockPanelDemo

        if DockPanelDemo not in _script_capabilities:
            raise RuntimeError("Missing Dock Panel Demo capability")
        _dock_capability = DockPanelDemo()
    _require_success(_dock_capability.execute())
    if _panel is None:
        raise RuntimeError("Dock Panel Demo did not create a panel")
    return _panel.id


def dispatch_dock_panel(configuration):
    global _dock_request
    request = json.loads(configuration)
    if not isinstance(request, dict):
        raise TypeError("Invalid dock panel request")
    action = request.get("action")
    if action not in ("open", "message", "close"):
        raise ValueError("Unknown dock panel action")
    panel_id = request.get("panel_id")
    if action != "open" and (type(panel_id) is not int or panel_id < 1):
        raise ValueError("Invalid dock panel ID")
    message = request.get("message")
    if action == "message" and not isinstance(message, dict):
        raise TypeError("Invalid dock panel message")

    _dock_request = _DockRequest(request.get("objects"))
    try:
        if action == "open":
            panel_id = _open_dock_panel()
        elif _panel is not None and _panel.id == panel_id:
            if action == "close":
                _panel.close()
            elif _panel.on_message is not None:
                _panel.on_message(message)

        # A queued message from a closed page must never reach a later panel.
        panel = _panel if _panel is not None and _panel.id == panel_id else None
        response = dict(panel_id=panel_id, visible=panel.visible if panel is not None else False,
                        closed=panel is None, messages=_dock_request.messages)
        if action == "open":
            response.update(panel.page)
        return json.dumps(response)
    finally:
        _dock_request = None


def _single_line(text):
    return " ".join(str(text).replace("\0", " ").splitlines())


def _configured(capability, settings):
    instance = capability()
    options = instance.get_default_config().copy()
    options.update(settings)
    # The stamp is a single comment, never a G-code command.
    options["stamp_text"] = _single_line(options["stamp_text"])
    instance._configuration = json.dumps(options)
    return instance


def _copy_first_line(source, output):
    while block := source.read(_BLOCK_SIZE):
        separator = min((index for index in (block.find(b"\r"), block.find(b"\n"))
                         if index >= 0), default=-1)
        if separator < 0:
            output.write(block)
            continue

        end = separator + 1
        ending = block[separator:end]
        if ending == b"\r":
            if end == len(block):
                block += source.read(1)
            if block[end:end + 1] == b"\n":
                end += 1
                ending = b"\r\n"
        output.write(block[:end])
        return ending, block[end:]

    if source.tell():
        output.write(b"\n")
    return b"\n", b""


def _stream_stamp(context, target_path, text):
    host = _single_line(context.host) or "?"
    comment = f"; {text} (host={host})".encode("utf-8")
    with open(context.gcode_path, "rb") as source, open(target_path, "xb") as output:
        ending, remainder = _copy_first_line(source, output)
        output.write(comment + ending)
        output.write(remainder)
        while block := source.read(_BLOCK_SIZE):
            output.write(block)


def dispatch(gcode_path, output_name, host, configuration, target_path=None):
    # Explicit allowlist. Do not resolve a module name or path from a preset.
    import orca_gcode_stamp_plugin_any as stamp
    settings = json.loads(configuration)
    if not isinstance(settings, dict):
        raise TypeError("Invalid plugin settings")
    context = SimpleNamespace(step=_Step.psGCodePostProcess, gcode_path=gcode_path,
                              output_name=output_name, host=host, print=None, object=None)
    if target_path is not None:
        # The mobile adapter uses the desktop sample's comment settings and
        # writes to a caller-owned working path with bounded memory.
        instance = _configured(stamp.GCodeStamp, settings)
        _stream_stamp(context, target_path, stamp._stamp_text(instance))
        return True

    if stamp.GCodeStamp not in _registered:
        raise RuntimeError("Missing G-code Stamp capability")
    instance = _configured(stamp.GCodeStamp, settings)
    _require_success(instance.execute(context))
    return True


class _SlicePolygon:
    def __init__(self, collection, index):
        self.collection = collection
        self.index = index

    def offset(self, distance):
        first = self.collection.end
        self.collection.end = self.collection.call("offset", self.index, distance)
        return list(range(first, self.collection.end))


class _RegionSlices:
    def __init__(self, call, index):
        self.call = call
        self.count = call("region", index)
        self.end = 0

    @property
    def surfaces(self):
        return [SimpleNamespace(surface_type=self.call("type", i), expolygon=_SlicePolygon(self, i))
                for i in range(self.count)]

    def set(self, polygons, surface_type):
        self.call("set", surface_type, 0, polygons)

    def append(self, polygons, surface_type):
        self.call("append", surface_type, 0, polygons)


class _SliceLayer:
    def __init__(self, call, index):
        self.call = call
        self.count = call("layer", index)

    def regions(self):
        for index in range(self.count):
            yield SimpleNamespace(slices=_RegionSlices(self.call, index))

    def make_slices(self):
        self.call("merge")


def dispatch_inset(call, mm_per_unit, inset_mm):
    """Run the packaged desktop posSlice plugin on the current PrintObject.

    Walk layers and regions in order. The engine retains the polygons, and
    owns each temporary set of offset results until entering the next region.
    """
    from orca_inset_plugin_any import InsetEverySlice
    if InsetEverySlice not in _registered:
        raise RuntimeError("Missing Inset Every Slice capability")
    if not (0.01 <= inset_mm <= 10.0) or not (mm_per_unit > 0.0):
        raise ValueError("Invalid inset or scale")

    def layers():
        for index in range(call("layers")):
            yield _SliceLayer(call, index)

    instance = InsetEverySlice()
    instance._configuration = json.dumps({"inset_mm": inset_mm})
    context = SimpleNamespace(step=_Step.posSlice, object=SimpleNamespace(layers=layers),
                              cancelled=lambda: bool(call("cancelled")))
    slicing.unscale = lambda coordinate: coordinate * mm_per_unit
    try:
        _require_success(instance.execute(context))
        return True
    finally:
        del slicing.unscale


class _Point:
    def __init__(self, x, y):
        self.x = int(x)
        self.y = int(y)


class _Polygon:
    def __init__(self, points=()):
        self.points = [_Point(x, y) for x, y in points]

    def append(self, point):
        self.points.append(point)

    def coordinates(self):
        return [component for point in self.points for component in (point.x, point.y)]


host.Point = _Point
host.Polygon = _Polygon


class _FuzzyPolygon:
    def __init__(self, call, read_ring, index):
        self._call = call
        self._read = read_ring
        self._index = index
        self._holes = None

    @property
    def contour(self):
        return _Polygon(self._read(self._index, 0))

    @contour.setter
    def contour(self, value):
        self._call("contour", self._index, 0, value.coordinates())

    @property
    def holes(self):
        if self._holes is None:
            count = self._call("hole_count", self._index)
            self._holes = [_Polygon(self._read(self._index, hole + 1)) for hole in range(count)]
        return self._holes

    def set_holes(self, holes):
        coordinates = [len(holes)]
        for hole in holes:
            ring = hole.coordinates()
            coordinates.append(len(ring))
            coordinates.extend(ring)
        self._call("holes", self._index, 0, coordinates)
        self._holes = list(holes)


class _FuzzyLayer(_SliceLayer):
    def __init__(self, call, read_ring, index):
        super().__init__(call, index)
        self._read = read_ring

    def regions(self):
        for index in range(self.count):
            count = self.call("region", index)
            surfaces = (SimpleNamespace(expolygon=_FuzzyPolygon(self.call, self._read, surface))
                        for surface in range(count))
            yield SimpleNamespace(slices=SimpleNamespace(surfaces=surfaces))


def dispatch_fuzzy(call, read_ring, mm_per_unit, thickness, distance, fuzz_holes, skip_first_layer):
    from orca_fuzzy_slices_plugin_any import FuzzySlices
    if FuzzySlices not in _registered:
        raise RuntimeError("Missing Fuzzy Slices capability")
    if not (0.01 <= thickness <= 1.0 and 0.1 <= distance <= 10.0 and mm_per_unit > 0.0):
        raise ValueError("Invalid fuzzy thickness, point distance or scale")

    def layers():
        for index in range(call("layers")):
            yield _FuzzyLayer(call, read_ring, index)

    instance = FuzzySlices()
    instance._configuration = json.dumps(dict(thickness_mm=thickness, point_distance_mm=distance,
                                              fuzz_holes=fuzz_holes, skip_first_layer=skip_first_layer))
    context = SimpleNamespace(step=_Step.posSlice, object=SimpleNamespace(layers=layers),
                              cancelled=lambda: bool(call("cancelled")))
    slicing.unscale = lambda coordinate: coordinate * mm_per_unit
    try:
        _require_success(instance.execute(context))
        return True
    finally:
        del slicing.unscale


class _TwistPolygon:
    """Record the ordered desktop operations for one atomic native edit."""
    def __init__(self):
        self.operations = []

    def rotate(self, angle, center):
        self.operations.append((0, angle, 0.0, center.x, center.y))

    def translate(self, x, y):
        self.operations.append((1, x, y, 0, 0))

    def scale(self, factor):
        self.operations.append((2, factor, 0.0, 0, 0))


class _TwistLayer:
    def __init__(self, call, transform, index, z):
        self._call = call
        self._transform = transform
        self._index = index
        self.print_z = z

    def regions(self):
        def surfaces(count):
            for index in range(count):
                polygon = _TwistPolygon()
                yield SimpleNamespace(expolygon=polygon)
                if polygon.operations:
                    self._transform(index, polygon.operations)

        for index in range(self._call("layer", self._index)):
            count = self._call("region", index)
            yield SimpleNamespace(slices=SimpleNamespace(surfaces=surfaces(count)))

    def make_slices(self):
        self._call("merge")


def dispatch_twistify(call, read_z, transform, bounds, mm_per_unit, twist, taper, wobble, period, floor):
    from orca_twistify_plugin_any import Twistify
    if Twistify not in _registered:
        raise RuntimeError("Missing Twistify capability")

    def layers():
        result = []
        for index in range(call("layers")):
            if call("cancelled"):
                break
            result.append(_TwistLayer(call, transform, index, read_z(index)))
        return result

    instance = Twistify()
    instance._configuration = json.dumps(dict(twist_deg_per_mm=twist, taper_per_mm=taper,
        wobble_ampl_mm=wobble, wobble_period_mm=period, min_scale=floor))
    obj = SimpleNamespace(layers=layers, bounding_box=lambda: bounds,
                          model_object=lambda: SimpleNamespace(name=""))
    context = SimpleNamespace(step=_Step.posSlice, object=obj, cancelled=lambda: bool(call("cancelled")))
    slicing.unscale = lambda coordinate: coordinate * mm_per_unit
    try:
        _require_success(instance.execute(context))
        return True
    finally:
        del slicing.unscale
