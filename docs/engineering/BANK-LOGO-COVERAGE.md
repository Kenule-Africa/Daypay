# Bank logo coverage

Generated on 2026-12-09 from OnSwitch's production Nigerian institution directory (`GET /institution?country=NG&currency=NGN&channel=BANK`, retrieved by the owner the same day; snapshot `backend/tests/fixtures/onswitch/institutions-ng-2026-12-09.json`) and the manifest in `frontend/lib/bank-logos.ts`. `frontend/tests/bank-logos.test.mjs` recomputes these figures on every run and prints the coverage line. Architecture, sourcing rules and maintenance are in [WALLET-OPERATIONS.md § 15](WALLET-OPERATIONS.md#15-bank-logos-and-branding).

**Batch 3 (2026-12-10).** No change: identity verification and email add no bank logos, and coverage stays at 11 of 367.

**Batch 4 (2026-12-10).** No logos were added: no further authentic assets with recorded official sources were available. The activity list now shows these logos under the same code-and-name rule, and `090567` and `100010` remain blocked with the default icon.

**Customer UI redesign (2026-12-15).** At the owner's direction, 12 more official icons were downloaded from each institution's own website, bringing coverage to 23 of 367. Icons below 96 px (Access Bank 16 px, Taj Bank 42 × 32, OPay, Lotus Bank and FairMoney 48 px) were not used, because they blur in the 40 px tile. GTBank, Zenith, UBA, FCMB and PalmPay returned bot-challenge pages, Union Bank timed out, Unity Bank's domain did not resolve, and titantrustbank.com redirects to Union Bank (so Titan keeps the default icon). These need files from each institution's brand or press page, or from the owner.

## Summary

| Measure | Value |
|---|---|
| Directory entries | 367 |
| Distinct codes | 364 |
| Code lengths | 359 × 6 characters, 6 × 5 characters, 2 × 3 characters |
| Codes returned for more than one institution | 2 (`090567`, `100010`) |
| Entries showing an approved logo | 23 |
| Entries showing the default icon | 344 |

## Approved logos

Each is the institution's own website icon, downloaded from its official domain on 2026-12-09 and stored unmodified (SVGs checked to contain no scripts, handlers or external references). Usage: the institution's trademark, displayed only to identify the institution a customer chose; no endorsement is implied. Nothing was generated or taken from unofficial collections.

| Code | Institution (as issued) | File | Source |
|---|---|---|---|
| `000001` | Sterling Bank | `public/banks/ng/000001.png` | <https://sterling.ng/wp-content/uploads/2019/02/cropped-cropped-cropped-Sterling_favicon-192x192.png> |
| `000002` | Keystone Bank | `public/banks/ng/000002.png` | <https://www.keystonebankng.com/wp-content/uploads/2020/11/cropped-favicon-192x192.png> |
| `000007` | Fidelity Bank | `public/banks/ng/000007.svg` | <https://www.fidelitybank.ng/wp-content/uploads/2020/08/Fidelity-Bank-Icon-FAV-1-1.svg> |
| `000016` | First Bank | `public/banks/ng/000016.png` | <https://firstbankgroup.com/ng/wp-content/uploads/2021/04/First-Bank-Nigeria-favicon.png> |
| `000017` | Wema Bank | `public/banks/ng/000017.svg` | <https://www.wemabank.com/wema.svg> |
| `000022` | Suntrust Bank Nigeria Limited | `public/banks/ng/000022.png` | <https://suntrustng.com/wp-content/uploads/2021/06/cropped-cropped-logo-192x192.png> |
| `000023` | Providus Bank | `public/banks/ng/000023.png` | <https://www.providusbank.com/apple-touch-icon.png> |
| `000030` | Parallex | `public/banks/ng/000030.png` | <https://www.parallexbank.com/favicon_io/apple-touch-icon.png> |
| `000034` | Signature Bank | `public/banks/ng/000034.png` | <https://www.signaturebankng.com/apple-touch-icon.png> |
| `090267` | Kuda Microfinance Bank | `public/banks/ng/090267.png` | <https://www.kuda.com/wp-content/uploads/2026/07/cropped-Favicon-1-192x192.png> |
| `090405` | Moniepoint Microfinance Bank | `public/banks/ng/090405.svg` | <https://moniepoint.com/icon.svg> |
| `000006` | Jaiz Bank | `public/banks/ng/000006.png` | <https://jaizbankplc.com/favicon.ico> (256 px entry extracted) |
| `000008` | Polaris Bank | `public/banks/ng/000008.png` | <https://www.polarisbanklimited.com/wp-content/uploads/2022/12/logo-new-small.png> |
| `000010` | Ecobank Nigeria Plc | `public/banks/ng/000010.png` | <https://ecobank.com/img/eco/apple-touch-icon.png> |
| `000012` | Stanbic Ibtc Bank Ltd | `public/banks/ng/000012.png` | <https://www.stanbicibtcbank.com/static_file/assets/favicons/android-icon-192x192.png> |
| `000021` | Standard Chartered Bank Nigeria Ltd | `public/banks/ng/000021.png` | <https://av.sc.com/ng/content/images/content/images/cropped-512x512-1-200x200.png> |
| `000027` | Globus Bank | `public/banks/ng/000027.png` | <https://www.globusbank.com/Images/globus_large_favicon.ico> (256 px entry extracted) |
| `000031` | Premium Trust Bank | `public/banks/ng/000031.png` | <https://premiumtrustbank.com/img/img-faviconlogo.png> (scaled to 256 px) |
| `090110` | VFD Microfinance Bank | `public/banks/ng/090110.png` | <https://vbank.ng/wp-content/uploads/2024/06/Frame-283360.svg> (rendered to 256 px PNG; the SVG embeds a raster) |
| `090286` | Safe Haven Microfinance Bank | `public/banks/ng/090286.png` | <https://safehavenmfb.com/assets/images/favicon.ico> (256 px entry extracted) |
| `100002` | Paga | `public/banks/ng/100002.png` | <https://framerusercontent.com/images/wBWR0azkpjUFRnNA0JnwEb1h26A.png> declared as the icon of https://www.mypaga.com/ (scaled to 256 px) |
| `100026` | Carbon | `public/banks/ng/100026.png` | <https://cdn.prod.website-files.com/6453bf08503f6d73d5ffe98e/6a0ad827b36bc21251216ff9_Main%20Icon.png> declared as the icon of https://getcarbon.co/ (scaled to 256 px) |
| `120003` | Momo Psb | `public/banks/ng/120003.png` | <https://momo.mtn.com/wp-content/uploads/sites/15/2022/07/MoMo-App-Badge-Flat-RGB.png;> momopsb.com redirects there (scaled to 256 px) |

## Provider anomalies (default icon, fail closed)

| Code | Names returned | Handling |
|---|---|---|
| `090567` | OK Microfinance Bank; Flutterwave Microfinance Bank; Orokam Microfinance Bank | Not offered, verified or paid to (DEC-034); default icon |
| `100010` | Teasy International; Teasy Mobile | Not offered, verified or paid to (DEC-034); default icon |

Names returned under more than one code (distinct institutions to the provider; routed by code, never merged):

- Ikire Microfinance Bank: `090275`, `090279`
- Net MFB: `90675`, `090675`
- Paga: `100002`, `327`
- Randalpha Microfinance Bank: `90496`, `090496`

## Missing logos

These show the default bank icon until an official asset is approved. Priority is the large commercial banks and the most used digital banks and mobile money operators; their official websites refused automated download on 2026-12-09 (bot protection, HTML in place of images, or no usable square icon) and need to be obtained from each institution's brand or press page, or supplied by the owner.

**Priority:** `000013` Guaranty Trust Bank, `000014` Access Bank, `000015` Zenith Bank, `000004` United Bank For Africa Plc, `000003` First City Monument Bank Plc, `000018` Union Bank, `000011` Unity Bank Plc, `000020` Heritage Bank, `000025` Titan Bank, `000029` Lotus Bank, `000026` Taj Bank, `100004` Opay, `100033` Palmpay, `090551` Fairmoney, `120004` Smartcash, `090992` Nuvion (Indulge) MFB.

<details><summary>All entries without an approved logo</summary>

| Code | Institution |
|---|---|
| `090270` | Ab Microfinance Bank |
| `070010` | Abbey Mortgage Bank |
| `090260` | Above Only Microfinance Bank |
| `090197` | Abu Microfinance Bank |
| `000014` | Access Bank |
| `100013` | Access Money |
| `100052` | Access Yello Beta |
| `090134` | Accion Microfinance Bank |
| `090483` | Ada Microfinance Bank |
| `090160` | Addosser Microfinance Bank |
| `090268` | Adeyemi College Staff Microfinance Bank |
| `50134` | Advancly MFB |
| `090614` | Aella MFB |
| `090292` | Afekhafe Microfinance Bank |
| `100028` | Ag Mortgage Bank |
| `090698` | Akalabo MFB |
| `090531` | Aku Microfinance Bank |
| `090133` | Al Barakah Microfinance Bank |
| `090259` | Alekun Microfinance Bank |
| `090297` | Alert Microfinance Bank |
| `090131` | Allworkers Microfinance Bank |
| `090169` | Alpha Kapital Microfinance Bank |
| `090116` | Amml Microfinance Bank |
| `090645` | Amucha Microfinance Bank |
| `090143` | Apeks Microfinance Bank |
| `090282` | Arise Microfinance Bank |
| `090001` | Aso Savings |
| `090287` | Assetmatrix Microfinance Bank |
| `090473` | Assets MFB |
| `090172` | Astrapolaris Microfinance Bank |
| `090264` | Auchi Microfinance Bank |
| `090478` | Avuenegbe Microfinance Bank |
| `090633` | Awacash Microfinance Bank |
| `090188` | Baines Credit Microfinance Bank |
| `090326` | Balogun Gambari Microfinance Bank |
| `090651` | Bam Microfinance Bank |
| `090529` | Bankly MFB |
| `090136` | Baobab Microfinance Bank |
| `090127` | Bc Kash Microfinance Bank |
| `090615` | Beststar MFB |
| `090683` | Bethel Microfinance Bank |
| `090336` | Bipc Microfinance Bank |
| `090117` | Boctrust Microfinance Bank Limited |
| `090703` | Bokkos MFB |
| `090501` | Boromu Microfinance Bank |
| `090176` | Bosak Microfinance Bank |
| `090148` | Bowen Microfinance Bank |
| `050006` | Branch International Financial Services |
| `070015` | Brent Mortgage Bank |
| `090308` | Brightway Microfinance Bank |
| `090613` | Build Microfinance Bank |
| `090682` | Buypower Microfinance Bank |
| `51319` | Capitalmetriq |
| `090634` | Cashbridge Microfinance Bank |
| `090360` | Cashconnect Microfinance Bank |
| `100005` | Cellulant |
| `090154` | Cemcs Microfinance Bank |
| `100015` | Chams Mobile |
| `090141` | Chikum Microfinance Bank |
| `000009` | Citibank Nigeria |
| `070027` | Citycode Mortgage Bank |
| `090482` | Clearpay Microfinance Bank |
| `090374` | Coastline Microfinance Bank |
| `090380` | Conpro Microfinance Bank |
| `090130` | Consumer Microfinance Bank |
| `100032` | Contec Global Infotech Limited |
| `090365` | Corestep Microfinance Bank |
| `060001` | Coronation Bank |
| `050001` | County Finance Limited |
| `070006` | Covenant MFB |
| `090159` | Credit Afrique Microfinance Bank |
| `090560` | Crust Microfinance Bank |
| `090414` | Crutech MFB |
| `090686` | Csd Microfinance Bank |
| `090596` | Dal MFB |
| `090673` | Davenport Microfinance Bank |
| `090391` | Davodani Microfinance Bank |
| `090167` | Daylight Microfinance Bank |
| `090723` | Destiny MFB |
| `000005` | Diamond Bank |
| `090404` | Doje Microfinance Bank Limited |
| `090721` | Dw MFB |
| `090156` | E Barcs Microfinance Bank |
| `090294` | Eagle Flight Microfinance Bank |
| `090674` | Earnwell Microfinance Bank |
| `100021` | Eartholeum |
| `100008` | Ecobank Xpress Account |
| `100030` | Ecomobile |
| `090694` | Ejindu MFB |
| `090389` | Ek Reliable Microfinance Bank |
| `090552` | Ekimogun MFB |
| `090097` | Ekondo Microfinance Bank |
| `090273` | Emerald Microfinance Bank |
| `090114` | Empire Trust Microfinance Bank |
| `000019` | Enterprise Bank |
| `090166` | Eso E Microfinance Bank |
| `100006` | Etranzact |
| `090304` | Evangel Microfinance Bank |
| `090332` | Evergreen Microfinance Bank |
| `090678` | Excel Microfinance Bank |
| `090328` | Eyowo |
| `090551` | Fairmoney |
| `090179` | Fast Microfinance Bank |
| `060002` | Fbnquest Merchant Bank |
| `100031` | Fcmb Mobile |
| `090290` | Fct Microfinance Bank |
| `090398` | Federal Polytechnic Nekede Microfinance Bank |
| `090298` | Fedpoly Nasarawa Microfinance Bank |
| `100001` | Fets |
| `050002` | Fewchore Finance Comapny Limited |
| `090153` | Ffs Microfinance Bank |
| `100019` | Fidelity Mobile |
| `090126` | Fidfund Microfinance Bank |
| `110072` | Finance Company Limited |
| `090111` | Finatrust Microfinance Bank |
| `090400` | Finca Microfinance Bank |
| `090366` | Firmus Microfinance Bank |
| `000003` | First City Monument Bank Plc |
| `070014` | First Generation Mortgage Bank |
| `090285` | First Option Microfinance Bank |
| `090164` | First Royal Microfinance Bank |
| `090107` | First Trust Mortgage Bank Plc |
| `100014` | Firstmonie Wallet |
| `090567` | Flutterwave Microfinance Bank |
| `090709` | Focus MFB |
| `070002` | Fortis Microfinance Bank |
| `100016` | Fortis Mobile |
| `400001` | Fsdh |
| `090145` | Fullrange Microfinance Bank |
| `090158` | Futo Microfinance Bank |
| `090591` | Gabsyn Microfinance Bank Limited |
| `090691` | Garun Mallam MFB |
| `070009` | Gateway Mortgage Bank |
| `050026` | Gdl Finance |
| `103` | Globus |
| `090278` | Glory Microfinance Bank |
| `090574` | Goldman Microfinance Bank |
| `090664` | Good Shepherd Microfinance Bank |
| `090687` | Gosifechukwu MFB |
| `090122` | Gowans Microfinance Bank |
| `090335` | Grants Microfinance Bank |
| `090599` | Greenacres MFB |
| `090178` | Greenbank Microfinance Bank |
| `060004` | Greenwich Merchant Bank |
| `090195` | Grooming Microfinance Bank |
| `100009` | Gt Mobile |
| `090385` | Gti Microfinance Bank |
| `000013` | Guaranty Trust Bank |
| `090147` | Hackman Microfinance Bank |
| `070017` | Haggai Mortgage Bank Limited |
| `090539` | Halo Microfinance Bank |
| `090121` | Hasal Microfinance Bank |
| `090363` | Headway Microfinance Bank |
| `100017` | Hedonmark |
| `000020` | Heritage Bank |
| `120002` | Hopepsb |
| `090118` | Ibile Microfinance Bank |
| `090725` | Ihiala MFB |
| `090324` | Ikenne Microfinance Bank |
| `090275` | Ikire Microfinance Bank |
| `090279` | Ikire Microfinance Bank |
| `090681` | Ikoyi Ile Microfinance Bank |
| `090370` | Ilisan Microfinance Bank |
| `090258` | Imo State Microfinance Bank |
| `100024` | Imperial Homes Mortgage Bank |
| `090670` | Imsu Microfinance Bank |
| `090157` | Infinity MFB |
| `070016` | Infinity Trust Mortgage Bank |
| `100029` | Innovectives Kesh |
| `090434` | Insight Microfinance Bank |
| `100027` | Intellfin |
| `090386` | Interland Microfinance Bank |
| `090149` | Irl Microfinance Bank |
| `090377` | Isaleoyo Microfinance Bank |
| `090701` | Isua MFB |
| `090353` | Isuofia Microfinance Bank |
| `090629` | Japay Microfinance Bank |
| `090003` | Jubilee Life |
| `090320` | Kadpoly Microfinance Bank |
| `090669` | Kadupe Microfinance Bank |
| `090667` | Kayi Microfinance Bank |
| `090554` | Kayvee Microfinance Bank |
| `090602` | Kenechukwu Microfinance Bank |
| `090299` | Kontagora Microfinance Bank |
| `070012` | Lagos Building And Investment Company |
| `90052` | Lagos Building Investment Company Plc |
| `090177` | Lapo Microfinance Bank |
| `090271` | Lavender Microfinance Bank |
| `090372` | Legend Microfinance Bank |
| `090420` | Letshego MFB |
| `090435` | Links Microfinance Bank |
| `090620` | Loma Microfinance Bank |
| `000029` | Lotus Bank |
| `090265` | Lovonus Microfinance Bank |
| `100035` | M |
| `090605` | Madobi MFB |
| `090171` | Mainstreet Microfinance Bank |
| `090383` | Manny Microfinance Bank |
| `090321` | Mayfair Microfinance Bank |
| `070019` | Mayfresh Mortgage Bank |
| `090280` | Megapraise Microfinance Bank |
| `090113` | Microvis Microfinance Bank |
| `090281` | Mint Finex MFB |
| `090763` | Mint Microfinance Bank |
| `090685` | Mm Microfinance Bank |
| `090362` | Molusi Microfinance Bank |
| `100020` | Money Box |
| `090129` | Money Trust Microfinance Bank |
| `090144` | Moneyfield Microfinance Bank |
| `120005` | Moneymaster Psb |
| `090392` | Mozfin Microfinance Bank |
| `070028` | Mutual Alliance Mortgage Bank |
| `090190` | Mutual Benefits MFB |
| `090151` | Mutual Trust Microfinance Bank |
| `90679` | Nddc Microfinance Bank |
| `090128` | Ndiorah Microfinance Bank |
| `090329` | Neptune Microfinance Bank |
| `090675` | Net MFB |
| `90675` | Net MFB |
| `090205` | New Dawn Microfinance Bank |
| `090378` | New Golden Pastures Microfinance Bank |
| `090263` | Nigerian Navy Microfinance Bank |
| `090194` | Nirsal National Microfinance Bank |
| `090283` | Nnew Women Microfinance Bank |
| `060003` | Nova Merchant Bank |
| `090734` | Novus MFB |
| `070001` | Npf Microfinance Bank |
| `090676` | Nuggets MFB |
| `090364` | Nuture Microfinance Bank |
| `090992` | Nuvion (Indulge) MFB |
| `090399` | Nwannegadi Microfinance Bank |
| `090333` | Oche Microfinance Bank |
| `090576` | Octopus Microfinance Bank |
| `090119` | Ohafia Microfinance Bank |
| `090567` | OK Microfinance Bank |
| `090646` | Okengwe Microfinance Bank |
| `090161` | Okpoga Microfinance Bank |
| `090272` | Olabisi Onabanjo University Microfinance |
| `090696` | Olive MFB |
| `090295` | Omiye Microfinance Bank |
| `070007` | Omoluabi |
| `100004` | Opay |
| `000036` | Optimus Bank |
| `090567` | Orokam Microfinance Bank |
| `090396` | Oscotech Microfinance Bank |
| `090542` | Otuo Microfinance Bank |
| `327` | Paga |
| `070008` | Page MFBank |
| `100033` | Palmpay |
| `090390` | Parkway Microfinance Bank |
| `100003` | Parkway Readycash |
| `090680` | Pathfinder Microfinanace Bank Limited |
| `090317` | Patrickgold Microfinance Bank |
| `110001` | Payattitude Online |
| `120001` | Payment Service Bank |
| `110006` | Paystack Payments Limited |
| `090137` | Pecantrust Microfinance Bank |
| `090196` | Pennywise Microfinance Bank |
| `090135` | Personal Trust Microfinance Bank |
| `090165` | Petra Mircofinance Bank Plc |
| `050021` | Pfi Finance Company Limited |
| `090289` | Pillar Microfinance Bank |
| `070013` | Platinum Mortgage Bank |
| `090534` | Polyibadan MFB |
| `090296` | Polyunwana Microfinance Bank |
| `090779` | Premier Microfinance Bank |
| `090274` | Prestige Microfinance Bank |
| `090495` | Prospa Capital Microfinance Bank |
| `090689` | Prospects MFB |
| `090642` | Prosperity MFB |
| `090690` | Prudent Microfinance Bank |
| `090303` | Purplemoney Microfinance Bank |
| `090569` | Qube Microfinance Bank |
| `090261` | Quickfund Microfinance Bank |
| `000024` | Rand Merchant Bank |
| `090496` | Randalpha Microfinance Bank |
| `90496` | Randalpha Microfinance Bank |
| `070011` | Refuge Mortgage Bank |
| `090125` | Regent Microfinance Bank |
| `090463` | Rehoboth Microfinance Bank |
| `090198` | Renmoney Microfinance Bank |
| `090322` | Rephidim Microfinance Bank |
| `090449` | Rex Microfinance Bank |
| `090132` | Richway Microfinance Bank |
| `090547` | Rockshield Microfinance Bank |
| `090138` | Royal Exchange Microfinance Bank |
| `090535` | Rsu Microfinance Bank |
| `090175` | Rubies Microfinance Bank |
| `090006` | Safetrust |
| `090140` | Sagamu Microfinance Bank |
| `090513` | Seap Microfinance Bank |
| `090112` | Seed Capital Microfinance Bank |
| `090369` | Seedvest Microfinance Bank |
| `090502` | Shalom MFB |
| `120004` | Smartcash |
| `090325` | Sparkle Microfinance Bank |
| `100007` | Stanbic Ibtc Ease Wallet |
| `090162` | Stanford Microfinanace Bank |
| `090262` | Stellas Microfinance Bank |
| `100022` | Sterling Mobile |
| `090305` | Sulspap Microfinance Bank |
| `100023` | Tagpay |
| `000026` | Taj Bank |
| `080002` | Taj Pinspay |
| `090115` | Tcf MFB |
| `100010` | Teasy International |
| `100010` | Teasy Mobile |
| `090373` | Think Finance Microfinance Bank |
| `000025` | Titan Bank |
| `100039` | Titan Paystack Microfinance Bank |
| `090663` | Treasures Microfinance Bank |
| `090146` | Trident Microfinance Bank |
| `050023` | Trives Finance Company Ltd |
| `090327` | Trust Microfinance Bank |
| `090123` | Trustbanc J Microfinance Bank Limited |
| `090276` | Trustfund Microfinance Bank |
| `090672` | Tsanyawa Microfinance Bank |
| `090315` | U C Microfinance Bank |
| `090706` | Ucee MFB |
| `090514` | Umuchinemere Procredit Microfinance Bank |
| `090331` | Unaab Microfinance Bank |
| `090193` | Unical Microfinance Bank |
| `000018` | Union Bank |
| `000004` | United Bank For Africa Plc |
| `000011` | Unity Bank Plc |
| `090338` | Uniuyo Microfinance Bank |
| `090251` | University Of Nigeria Nsukka Microfinance Bank |
| `090619` | Ure Microfinance Bank |
| `110009` | Venture Garden Nigeria Limited |
| `090150` | Virtue Microfinance Bank |
| `090139` | Visa Microfinance Bank |
| `100012` | Vt Networks |
| `090699` | Wesley MFB |
| `090120` | Wetland Microfinance Bank Limited |
| `090631` | Wra MFB |
| `090253` | Wudil Microfinance Bank |
| `100040` | Xpress Wallet |
| `090124` | Xslnce Microfinance Bank |
| `090142` | Yes Microfinance Bank |
| `090252` | Yobe Microfinance Bank |
| `000015` | Zenith Bank |
| `100018` | Zenith Mobile |
| `100025` | Zinternet Kongapay |
| `090718` | Zitra MFB |

</details>
