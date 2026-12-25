"""Options of a benchmark run, read from a TOML file."""

import tomllib
from pathlib import Path
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, PositiveInt

ProjectName = Literal["rust", "web"]
WorkloadName = Literal["build", "data", "io", "small-files", "memory", "history"]
CandidateName = Literal["plain-copy", "overlay-trim", "overlay-split", "snapshots"]


class Options(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)


class Build(Options):
    projects: list[ProjectName]
    checkpoints: PositiveInt


class Data(Options):
    steps: PositiveInt
    tables: PositiveInt
    table_rows: PositiveInt
    sheets: PositiveInt
    sheet_rows: PositiveInt
    database_rows: PositiveInt
    images: PositiveInt


class IO(Options):
    seconds: PositiveInt
    file_mb: PositiveInt
    block_kb: PositiveInt
    read_percent: int = Field(ge=0, le=100)
    fsync_every: PositiveInt


class SmallFiles(Options):
    files: PositiveInt
    bytes: int = Field(gt=0, le=65536)


class Memory(Options):
    project: ProjectName


class History(Options):
    checkpoints: PositiveInt


class Config(Options):
    candidates: list[CandidateName]
    workloads: list[WorkloadName]
    agents: PositiveInt
    repeats: PositiveInt
    build: Build
    data: Data
    io: IO
    small_files: SmallFiles = Field(alias="small-files")
    memory: Memory
    history: History


def load(path: Path) -> Config:
    return Config.model_validate(tomllib.loads(path.read_text()))
