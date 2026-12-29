pytest_plugins = ["blobly.pytest_plugin"]


def pytest_addoption(parser):
    """what test_blocks.py starts, on the PC only"""
    parser.addoption("--chip", help="boards/linux/build/chip")
    parser.addoption("--image", action="append", help="a core's image, core 0's first")
    parser.addoption("--can", help="the CAN interface to be on, instead of a software bus")
