#!/usr/bin/env python3
"""Timing-dependent balance sequences, with raw ioctls from threads.

race.py <mount> <end_epoch_secs>

Two rounds alternate until the end time:

  pause_vs_resume   A balance runs. One thread pauses it; another keeps
                    asking to resume. A resume that gets the mutex after the
                    balance stopped but before the pausing thread has
                    dropped its request fails with EINVAL in btrfs_balance's
                    entry check, and that error path resets the balance.
                    Otherwise the resume succeeds and the round cancels it.

  cancel_vs_resume  A paused balance. One thread cancels it, another
                    resumes it at the same moment: the same entry check, on
                    the cancel request.

Each round ends with no balance. Outcomes are counted and printed; nothing
here decides pass or fail.
"""
import collections
import errno
import fcntl
import os
import struct
import sys
import threading
import time

BALANCE_V2 = 0xC4009420       # _IOWR(0x94, 32, struct btrfs_ioctl_balance_args)
BALANCE_CTL = 0x40049421      # _IOW(0x94, 33, int)
BALANCE_PROGRESS = 0x84009422 # _IOR(0x94, 34, struct btrfs_ioctl_balance_args)
CTL_PAUSE, CTL_CANCEL = 1, 2
F_DATA, F_RESUME = 1 << 0, 1 << 4

mnt, end = sys.argv[1], float(sys.argv[2])
outcomes = collections.Counter()


def balance(flags):
    """The balance ioctl; returns its value or an errno name. Blocks while
    the balance runs. A positive value is a btrfs status, not an errno:
    8 is BTRFS_ERROR_DEV_EXCL_RUN_IN_PROGRESS."""
    fd = os.open(mnt, os.O_RDONLY)
    try:
        return str(fcntl.ioctl(fd, BALANCE_V2,
                               bytearray(struct.pack("<Q", flags).ljust(1024, b"\0"))))
    except OSError as e:
        return errno.errorcode.get(e.errno, str(e.errno))
    finally:
        os.close(fd)


def ctl(cmd):
    fd = os.open(mnt, os.O_RDONLY)
    try:
        fcntl.ioctl(fd, BALANCE_CTL, cmd)
        return "0"
    except OSError as e:
        return errno.errorcode.get(e.errno, str(e.errno))
    finally:
        os.close(fd)


def spawn(fn, *args):
    box = []
    t = threading.Thread(target=lambda: box.append(fn(*args)))
    t.start()
    return t, box


def state():
    """"running", "idle" (a balance exists and is not running) or "none"."""
    fd = os.open(mnt, os.O_RDONLY)
    try:
        buf = bytearray(1024)
        fcntl.ioctl(fd, BALANCE_PROGRESS, buf)
        return "running" if struct.unpack_from("<Q", buf, 8)[0] & 1 else "idle"
    except OSError:
        return "none"
    finally:
        os.close(fd)


def resume_when_stopped(box):
    """Resume the moment the balance is seen to have stopped.

    The progress ioctl is polled because it is not traced: retrying the
    resume itself while the balance runs put 770,000 events in one trace.
    """
    while True:
        st = state()
        if st == "none":
            box.append("ENOTCONN (not tried)")
            return
        if st == "idle":
            r = balance(F_RESUME)
            if r != "EINPROGRESS":
                box.append(r)
                return


def cleanup():
    while ctl(CTL_CANCEL) != "ENOTCONN":
        time.sleep(0.01)


def pause_vs_resume():
    starter, _ = spawn(balance, F_DATA)
    time.sleep(0.3)
    rbox = []
    resumer = threading.Thread(target=resume_when_stopped, args=(rbox,))
    pauser, pbox = spawn(ctl, CTL_PAUSE)
    resumer.start()
    pauser.join()
    starter.join()
    # a resume that succeeded is now running and blocks until cancelled
    time.sleep(0.2)
    if resumer.is_alive():
        ctl(CTL_CANCEL)
    resumer.join()
    cleanup()
    outcomes[f"pause_vs_resume: pause={pbox[0]} resume={rbox[0]}"] += 1


def cancel_vs_resume():
    starter, _ = spawn(balance, F_DATA)
    time.sleep(0.3)
    ctl(CTL_PAUSE)
    starter.join()
    canceller, cbox = spawn(ctl, CTL_CANCEL)
    resumer, rbox = spawn(balance, F_RESUME)
    canceller.join()
    time.sleep(0.2)
    if resumer.is_alive():
        ctl(CTL_CANCEL)
    resumer.join()
    cleanup()
    outcomes[f"cancel_vs_resume: cancel={cbox[0]} resume={rbox[0]}"] += 1


n = 0
while time.time() < end:
    (pause_vs_resume if n % 2 == 0 else cancel_vs_resume)()
    n += 1
for k, v in sorted(outcomes.items()):
    print(f"[balance]   {v:3d} x {k}")
