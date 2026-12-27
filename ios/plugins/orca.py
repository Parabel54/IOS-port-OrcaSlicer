"""Bundled Orca slicing-pipeline API for the post-export step only.

Only reviewed modules inside the application bundle are on the search path.
This implements registration and dispatch. It is not a Python sandbox.
"""
import json
from types import SimpleNamespace

_registered = []
_packages = []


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


def dispatch(gcode_path, output_name, host, configuration):
    # Explicit allowlist. Do not resolve a module name or path from a preset.
    import orca_gcode_stamp_plugin_any  # noqa: F401
    if not _registered:
        raise RuntimeError("Missing slicing-pipeline capability")
    config = json.loads(configuration)
    if not isinstance(config, dict):
        raise TypeError("Invalid plugin settings")
    context = SimpleNamespace(step=_Step.psGCodePostProcess, gcode_path=gcode_path,
                              output_name=output_name, host=host, print=None, object=None)
    for capability in _registered:
        instance = capability()
        options = instance.get_default_config().copy()
        options.update(config)
        # A user-supplied stamp is a single comment, never a G-code command.
        options["stamp_text"] = " ".join(str(options["stamp_text"]).replace("\0", " ").splitlines())
        instance._configuration = json.dumps(options)
        result = instance.execute(context)
        if not isinstance(result, ExecutionResult) or not result.ok:
            raise RuntimeError(getattr(result, "message", "Plugin failed"))
    return True
