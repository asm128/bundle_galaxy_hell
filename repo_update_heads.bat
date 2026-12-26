@echo off

REM Array of repositories
set "repos=gpk zlib"

REM Loop through each repository
for %%i in (%repos%) do (
    cd %%i
    git checkout master
    git pull
    cd ..
    git add %%i
)

git commit -m "Updated submodules to latest heads."
git push