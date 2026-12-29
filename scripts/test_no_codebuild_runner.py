"""CodeBuild is not a runner backend any more (t_51cbbb69).

infraestructure#614 destroyed the staging CodeBuild runner projects and their
webhooks, so a job labelled codebuild-<project>-<run_id>-<attempt> would sit in
the queue forever. No workflow or composite action may name the old project
variable, and no runs-on may carry a codebuild label. The db-migrate CodeBuild
project is started by a utility job through the AWS CLI; it is not a runner and
is not matched here (only runs-on lines are checked for the label).
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Built from parts so this guard's own text never matches a repo-wide grep.
OLD_VAR = "KORZ_" + "CODEBUILD_" + "PROJECT"


def github_files():
    files = sorted(p for p in (ROOT / ".github").rglob("*") if p.is_file() and p.suffix in {".yml", ".yaml"})
    assert files, "no workflow files found"
    return files


def test_no_workflow_names_the_codebuild_project_variable():
    hits = []
    for path in github_files():
        for n, line in enumerate(path.read_text().splitlines(), 1):
            if OLD_VAR in line:
                hits.append(f"{path.relative_to(ROOT)}:{n}")
    assert hits == []


def test_no_runs_on_carries_a_codebuild_label():
    hits = []
    for path in github_files():
        for n, line in enumerate(path.read_text().splitlines(), 1):
            if line.lstrip().startswith("runs-on:") and "codebuild" in line.lower():
                hits.append(f"{path.relative_to(ROOT)}:{n}")
    assert hits == []


def test_the_guard_reads_the_build_workflows():
    names = {p.name for p in github_files()}
    assert {"build-docker-ecr.yml", "publish-ghcr.yml", "deploy-lambda.yml"} <= names
