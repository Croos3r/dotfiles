#!/usr/bin/env python3
"""Print crypto prices for waybar, using DefiLlama's keyless coins API.

Each non-[general] section in ~/.config/waybar/crypto-config is one coin.
The section name is the CoinGecko id (e.g. [bitcoin]). For coins DefiLlama
can't resolve by CoinGecko id, set `id = <chain>:<token contract>` in the
section instead.

On any failure nothing is printed to stdout (the reason goes to stderr), so
crypto_status.sh falls back to its ":'(" placeholder.
"""

import configparser
import sys
from os.path import expanduser

import requests

API = "https://coins.llama.fi"
TIMEOUT = 10  # seconds


def load_config():
    config = configparser.ConfigParser()
    # File must be opened with utf-8 explicitly
    with open(expanduser("~/.config/waybar/crypto-config"), encoding="utf-8") as f:
        config.read_file(f)
    return config


def fetch(path, keys):
    resp = requests.get(f"{API}/{path}/{','.join(keys)}", timeout=TIMEOUT)
    resp.raise_for_status()
    return resp.json()["coins"]


def format_price(price):
    # Two decimals hide most of a sub-dollar coin's value, so keep 4
    # significant digits below 1.
    return f"{price:.2f}" if price >= 1 else f"{price:.4g}"


def main():
    config = load_config()
    general = config["general"]
    display = general.get("display", "both").strip()
    base_currency = general.get("base_currency", "USD").strip().upper()
    if base_currency != "USD":
        sys.exit(f"crypto.py: DefiLlama only prices in USD, got {base_currency}")

    # (icon, DefiLlama coin key) per configured coin, in config order.
    coins = [
        (config[name]["icon"], config[name].get("id", f"coingecko:{name}"))
        for name in config.sections()
        if name != "general"
    ]
    keys = [key for _, key in coins]

    try:
        prices = fetch("prices/current", keys)
        changes = fetch("percentage", keys) if display != "price" else {}
    except (requests.RequestException, ValueError, KeyError) as e:
        sys.exit(f"crypto.py: request failed: {e}")

    parts = []
    for icon, key in coins:
        price = prices.get(key, {}).get("price")
        change = changes.get(key)
        price_str = format_price(price) if price is not None else "?"
        change_str = f"{change:+.2f}%" if change is not None else "?"
        if display == "price":
            parts.append(f"{icon} {price_str}")
        elif display == "percentage":
            parts.append(f"{icon} {change_str}")
        else:  # "both"
            parts.append(f"{icon} {price_str}/{change_str}")

    print("  ".join(parts))


if __name__ == "__main__":
    main()
