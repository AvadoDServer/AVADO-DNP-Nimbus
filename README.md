# AVADO Nimbus

Nimubs ETH2 beacon chain & validator on AVADO

* Releases: https://github.com/status-im/nimbus-eth2/releases
* Command line options: https://nimbus.guide/options.html

## Development

Install the AVADO SDK:
```
npm i -g https://github.com/AvadoDServer/AVADOSDK.git`
```

## Testing locally

Modify the Dockerfile in the `build` folder and test it locally using `docker-compose build` and `docker-compose up` until it works as expected.

## Building and testing

`avadosdk build` will build the package and upload to your AVADO box's IPFS server.

## update flow & tagging your repo

This is a suggested flow to upgrade your package when you want to release a new version:

```
avadosdk increase patch
avadosdk build --provider http://80.208.229.228:5001
git add dappnode_package.json docker-compose.yml releases.json
git commit -m"new release"
git push
```

## Licence

AVADO's own code in this repository is licensed under the [GNU General Public License v3.0](LICENSE). Programs and files from other projects that are used or packaged here keep their own licences.
