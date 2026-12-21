{
  lib,
  buildPythonPackage,
  fetchFromGitHub,
  setuptools,
  numpy,
  pillow,
}:
buildPythonPackage (_: {
  pname = "gclib";
  version = "1.0.0-unstable-2025-04-04";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "LagoLunatic";
    repo = "gclib";
    rev = "3072ee11fd2293fe0beb137616e91311e384176f";
    hash = "sha256-1XSiaVYU8dlprur4VfaCW4gaIVMNfC7JdyYbvxZMEDQ=";
  };

  patches = [
    ./python-3.14.patch
  ];

  build-system = [setuptools];

  dependencies = [
    numpy
    pillow
  ];

  pythonImportsCheck = [
    "gclib"
    "gclib.bunfoe"
    "gclib.j3d"
    "gclib.jpa"
    "gclib.jpc"
  ];

  meta = {
    description = "Library for reading and writing GameCube file formats";
    homepage = "https://github.com/LagoLunatic/gclib";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [sirius902];
  };
})
