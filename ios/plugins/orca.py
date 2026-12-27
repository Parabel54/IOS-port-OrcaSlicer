"""Bundled Orca slicing-pipeline API for the post-export step only.

Only reviewed modules inside the application bundle are on the search path.
This implements registration and dispatch. It is not a Python sandbox.
"""
import json
from types import SimpleNamespace

_registered = []
_packages = []
_BLOCK_SIZE = 64 * 1024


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
    psGCodePostProcess = "psGCodePostProcess"


slicing = SimpleNamespace(SlicingPipelineCapabilityBase=_Pipeline, Step=_Step)


def register_capability(capability):
    if not issubclass(capability, _Pipeline):
        raise TypeError("This build supports only G-code post-processing")
    _registered.append(capability)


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

    if not _registered:
        raise RuntimeError("Missing slicing-pipeline capability")
    for capability in _registered:
        instance = _configured(capability, settings)
        result = instance.execute(context)
        if not isinstance(result, ExecutionResult) or not result.ok:
            raise RuntimeError(getattr(result, "message", "Plugin failed"))
    return True
