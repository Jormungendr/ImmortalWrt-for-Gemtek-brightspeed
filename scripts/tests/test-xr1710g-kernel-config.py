#!/usr/bin/env python3
"""Exercise the actual target makefile's kernel configuration merge on Linux.

Run from a configured AN7581 build tree with its feeds installed.
"""
import pathlib
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[2]
SYMBOLS = [
    f'CONFIG_{prefix}airoha_an7581_DEVICE_{device}'
    for prefix in ('TARGET_', 'TARGET_DEVICE_')
    for device in ('gemtek_xr1710g', 'gemtek_xr1710g-ubi')
]


REQUIRED_COMMON = (
    'CONFIG_NET_AIROHA_NPU=y',
    'CONFIG_MTD_UBI_FASTMAP=y',
    'CONFIG_CRYPTO_CHACHA20_NEON=y',
    'CONFIG_CRYPTO_POLY1305_NEON=y',
    'CONFIG_CRYPTO_AES_ARM64=y',
    'CONFIG_CRYPTO_AES_ARM64_BS=y',
    '# CONFIG_HARDEN_BRANCH_HISTORY is not set',
    '# CONFIG_CPU_MITIGATIONS is not set',
    'CONFIG_BPF_JIT_ALWAYS_ON=y',
    '# CONFIG_PREEMPT_NONE is not set',
    '# CONFIG_PREEMPT_NONE_BUILD is not set',
)


def merged_config(selected):
    command = [
        'make', '-s', '-C', str(ROOT / 'target/linux/airoha'),
        f'TOPDIR={ROOT}', 'TARGET_BUILD=1', 'SUBTARGET=an7581',
        '--eval=print-test-kernel-config:;@$(LINUX_CONF_CMD)',
        'print-test-kernel-config',
    ]
    command += [f'{symbol}={"y" if symbol == selected else ""}' for symbol in SYMBOLS]
    result = subprocess.run(command, check=True, text=True, capture_output=True)
    return result.stdout.splitlines()


for selected in [None, *SYMBOLS]:
    config = merged_config(selected)
    expected = ('# CONFIG_AIROHA_PON_COMPAT is not set' if selected else
                'CONFIG_AIROHA_PON_COMPAT=y')
    assert expected in config, (selected, expected)
    for line in REQUIRED_COMMON:
        assert line in config, (selected, line)
    assert ('CONFIG_PREEMPT_LAZY=y' in config or
            'CONFIG_PREEMPT_VOLUNTARY=y' in config), (selected, 'preemption model')
    ce_enabled = [
        line for line in config
        if line.startswith('CONFIG_CRYPTO_') and '_CE' in line and line.endswith(('=y', '=m'))
    ]
    assert not ce_enabled, (selected, ce_enabled)
    print(f'{selected or "shared PON defaults"}: passed')
print('XR1710G kernel config merge: all 5 cases passed')
