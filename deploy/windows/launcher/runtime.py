"""Run one Uvicorn worker in the AV sign-in and accept a graceful stdin stop."""

import asyncio
import sys
from threading import Thread

import uvicorn


async def serve(port: int) -> None:
    server = uvicorn.Server(uvicorn.Config(
        "main:app", host="127.0.0.1", port=port, workers=1, access_log=False,
    ))
    loop = asyncio.get_running_loop()

    def watch_controller() -> None:
        # End on the fixed stop command or EOF when the owning controller dies.
        for line in sys.stdin:
            if line.strip() == "stop":
                break
        if not loop.is_closed():
            loop.call_soon_threadsafe(setattr, server, "should_exit", True)

    Thread(target=watch_controller, daemon=True).start()
    await server.serve()


if __name__ == "__main__":
    asyncio.run(serve(int(sys.argv[1])))
