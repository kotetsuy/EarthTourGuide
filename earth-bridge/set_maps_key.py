"""Register the Maps key in the desktop keyring using a hidden prompt."""
import os

from maps_info import SECRET_ATTRS

if __name__ == "__main__":
    os.execl("/usr/bin/secret-tool", "secret-tool", "store",
             "--label=Google Maps Demo Key", *SECRET_ATTRS)
