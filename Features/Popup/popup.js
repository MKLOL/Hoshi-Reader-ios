//
//  popup.js
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  Copyright © 2023-2025 Yomitan Authors.
//  Copyright © 2021-2022 Yomichan Authors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

const KANA_PATTERN = /[\u3040-\u30FF\uFF66-\uFF9F]/;
const DEFAULT_HARMONIC_RANK = '9999999';
const SMALL_KANA_SET = new Set('ぁぃぅぇぉゃゅょゎァィゥェォャュョヮ');
const NUMERIC_TAG = /^\d+$/;
// this might not cover every tag
const POS_TAGS = new Set(['n', 'adj-i', 'adj-na', 'adj-no', 'v1', 'vk', 'vs', 'vs-i', 'vs-s', 'vz', 'vi', 'vt']);
let audioUrls = {};
let lastSelection = '';
let currentDictionaryMedia = null;
let selectedDictionaries = {};
let renderGeneration = 0;
const STRUCTURED_CONTENT_TAGS = new Set(['br', 'ruby', 'rt', 'rp', 'table', 'thead', 'tbody', 'tfoot', 'tr', 'td', 'th',
    'span', 'div', 'ol', 'ul', 'li', 'details', 'summary', 'a']);

const COMPACT_GLOSSARIES_ANKI = `.yomitan-glossary ul[data-sc-content="glossary"] > li:not(:first-child)::before, .yomitan-glossary .glossary-list > li:not(:first-child)::before { white-space: pre-wrap; content: " | "; display: inline; color: rgb(119, 119, 119); }
.yomitan-glossary ul[data-sc-content="glossary"] > li, .yomitan-glossary .glossary-list > li { display: inline; }
.yomitan-glossary ul[data-sc-content="glossary"], .yomitan-glossary .glossary-list { display: inline; list-style: none; padding-left: 0px; }`;

// https://github.com/yomidevs/yomitan/blob/d810b2f0842536d24ab82b6cd75d00841710e57b/ext/js/display/structured-content-generator.js#L64

// ai slop

// https://github.com/yomidevs/yomitan/blob/c0abb9e98a15aeb6b6f8f6e2d91fe5e54240b54a/ext/js/data/anki-note-data-creator.js#L177-L221

async function mineEntry(expression, reading, frequencies, pitches, rules, matched, entryIndex, popupSelectionText) {
    const idx = entryIndex || 0;
    const furiganaPlain = constructFuriganaPlain(expression, reading);
    currentDictionaryMedia = new Map();
    const glossary = constructGlossaryHtml(idx);
    const freqHarmonicRank = getFrequencyHarmonicRank(frequencies);
    const frequenciesHtml = constructFrequencyHtml(frequencies);
    const singleGlossaries = constructSingleGlossaryHtml(idx);
    const dictionaryMedia = currentDictionaryMedia;
    currentDictionaryMedia = null;
    const glossaryFirst = Object.values(singleGlossaries)[0] || '';
    const pitchPositions = constructPitchPositionHtml(pitches);
    const pitchCategories = constructPitchCategories(pitches, reading, rules);
    
    if (!audioUrls[idx] && window.audioSources?.length && window.needsAudio) {
        audioUrls[idx] = await fetchAudioUrl(expression, reading || expression);
    }
    
    const audio = audioUrls[idx] || '';
    
    return await webkit.messageHandlers.mineEntry.postMessage({
        expression,
        reading,
        matched,
        furiganaPlain,
        frequenciesHtml,
        freqHarmonicRank,
        glossary,
        glossaryFirst,
        singleGlossaries: JSON.stringify(singleGlossaries),
        pitchPositions,
        pitchCategories,
        popupSelectionText,
        audio,
        selectedDictionary: selectedDictionaries[idx]?.name || '',
        dictionaryMedia: JSON.stringify([...dictionaryMedia.values()])
    });
}

function glossaryTagName(node) {
    const tagName = STRUCTURED_CONTENT_TAGS.has(node.tag) ? node.tag : 'span';
    return tagName;
}

function configureGlossaryLink(element, tagName, node, exporting) {
    if (node.href && !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(node.href)) {
        // Only dictionary-internal lookup references are interactive.
        const index = node.href.indexOf('?');
        const query = index < 0 ? null : new URLSearchParams(node.href.slice(index + 1)).get('query');
        if (query) {
            element.setAttribute('href', '#');
            element.onclick = async (event) => {
                event.preventDefault();
                event.stopPropagation();
                const count = await webkit.messageHandlers.lookupRedirect.postMessage(query);
                if (count > 0) redirect(count);
            };
        }
    }
}

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L350

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L406

// this might be unreliable

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L366

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/display/pronunciation-generator.js#L38

async function fetchAudioUrl(expression, reading) {
    const templates = window.audioSources;
    if (!templates?.length) return null;
    
    for (const template of templates) {
        const url = template
        .replace('{term}', encodeURIComponent(expression))
        .replace('{reading}', encodeURIComponent(reading));
        try {
            const response = await fetch(`audio://?url=${encodeURIComponent(url)}`);
            const data = await response.json();
            if (data.type === 'audioSourceList' && data.audioSources?.[0]?.url) {
                return data.audioSources[0].url;
            }
        } catch {}
    }
    return null;
}

function createAudioButton(expression, reading, entryIndex) {
    const button = el('button', {
        className: 'audio-button',
        textContent: '♪',
        onclick: async () => {
            if (!audioUrls[entryIndex]) {
                audioUrls[entryIndex] = await fetchAudioUrl(expression, reading);
            }
            if (!audioUrls[entryIndex]) {
                showAudioError(button);
                return;
            }
            if (!playWordAudio(audioUrls[entryIndex])) {
                showAudioError(button);
            }
        }
    });
    return button;
}

function createEntryHeader(entry, idx) {
    const { expression, reading, matched, frequencies, pitches, rules } = entry;
    const header = el('div', { className: 'entry-header' });
    
    const expressionSpan = el('span', { className: 'expression' });
    let needsScroll = false;
    if (reading && reading !== expression) {
        needsScroll = buildFuriganaEl(expressionSpan, expression, reading);
    } else {
        expressionSpan.textContent = expression;
    }
    if (needsScroll) {
        const expressionScroll = el('div', { className: 'expression-scroll' });
        expressionScroll.appendChild(expressionSpan);
        header.appendChild(expressionScroll);
    } else {
        header.appendChild(expressionSpan);
    }
    
    const buttonsContainer = el('div', { className: 'header-buttons' });
    
    if (window.audioSources?.length) {
        buttonsContainer.appendChild(createAudioButton(expression, reading, idx));
    }
    
    const mineButton = el('button', {
        className: 'mine-button',
        textContent: '+',
        disabled: true,
        ontouchstart: () => {
            lastSelection = window.getSelection()?.toString() || '';
        },
        onclick: async () => {
            mineButton.disabled = true;
            const isAnkiConnect = await mineEntry(expression, reading, frequencies, pitches, rules, matched, idx, lastSelection);
            const checkDuplicate = async () => {
                const wasAdded = await webkit.messageHandlers.duplicateCheck.postMessage(expression);
                mineButton.textContent = wasAdded ? '✓' : '+';
                if (wasAdded) {
                    mineButton.classList.add('duplicate');
                }
                mineButton.disabled = wasAdded && !window.allowDupes;
            };
            
            if (isAnkiConnect) {
                await checkDuplicate();
            } else {
                setTimeout(checkDuplicate, 1000);
            }
        }
    });
    buttonsContainer.appendChild(mineButton);
    webkit.messageHandlers.duplicateCheck.postMessage(expression).then(isDuplicate => {
        if (isDuplicate) {
            mineButton.textContent = '✓';
            mineButton.classList.add('duplicate');
        }
        mineButton.disabled = isDuplicate && !window.allowDupes;
    });
    
    header.appendChild(buttonsContainer);
    
    return header;
}

// Whether a dictionary's section starts open, from the Collapse Dictionaries settings.
function dictionaryStartsOpen(dictName, isFirst) {
    const collapsed = window.collapseMode === 'Collapse All'
        || (window.collapseMode === 'Custom' && (window.collapsedDictionaries || []).includes(dictName));
    return !collapsed || Boolean(window.expandFirstDictionary && isFirst);
}

function createGlossarySection(dictName, contents, isFirst, entryIdx) {
    const details = el('details', { className: 'glossary-group' });
    details.open = dictionaryStartsOpen(dictName, isFirst);
    
    const summary = el('summary', { className: 'dict-label' });
    summary.appendChild(el('span', { className: 'dict-name', textContent: dictName }));
    let timer = null, longPressed = false;
    const toggleSelection = () => {
        longPressed = true;
        const selected = selectedDictionaries[entryIdx];
        selected?.label.classList.remove('selected');
        if (selected?.name === dictName) {
            delete selectedDictionaries[entryIdx];
        } else {
            selectedDictionaries[entryIdx] = { name: dictName, label: summary };
            summary.classList.add('selected');
        }
    };
    summary.addEventListener('pointerdown', () => {
        longPressed = false;
        timer = setTimeout(toggleSelection, 400);
    });
    const cancel = () => { clearTimeout(timer); };
    summary.addEventListener('pointerup', cancel);
    summary.addEventListener('pointercancel', cancel);
    summary.addEventListener('click', (e) => { if (longPressed) e.preventDefault(); });
    details.appendChild(summary);
    
    const dictWrapper = document.createElement('div');
    dictWrapper.setAttribute('data-dictionary', dictName);
    
    const dictStyle = window.dictionaryStyles?.[dictName] ?? '';
    dictWrapper.appendChild(el('style', {
        textContent: `
            [data-dictionary="${dictName}"] {
                @media (prefers-color-scheme: light) { color: #000; }
                @media (prefers-color-scheme: dark) { color: #fff; }
                ${dictStyle}
            }
        `.trim()
    }));
    
    const termTags = [...new Set(parseTags(contents[0]?.termTags))];
    const renderContent = (parent, content) => {
        try {
            renderStructuredContent(parent, JSON.parse(content), null, dictName);
        } catch {
            renderStructuredContent(parent, content, null, dictName);
        }
    };
    
    const termTagsRow = createGlossaryTags(termTags);
    if (termTagsRow) {
        dictWrapper.appendChild(termTagsRow);
    }
    
    if (contents.length > 1) {
        const ol = el('ol');
        let prevTags = null;
        contents.forEach((item) => {
            const li = el('li');
            const parsedTags = parseTags(item.definitionTags).filter(tag => !NUMERIC_TAG.test(tag));
            const posTags = [...new Set(parsedTags.filter(isPartOfSpeech))].sort();
            const currentTags = JSON.stringify(posTags);
            const filteredTags = parsedTags.filter(tag => !isPartOfSpeech(tag) || !(prevTags !== null && prevTags === currentTags));
            const tags = createGlossaryTags(filteredTags);
            if (tags) {
                li.appendChild(tags);
            }
            const content = el('div', { className: 'glossary-content' });
            renderContent(content, item.content);
            li.appendChild(content);
            ol.appendChild(li);
            prevTags = currentTags;
        });
        dictWrapper.appendChild(ol);
    } else {
        contents.forEach((item) => {
            const wrapper = el('div');
            const tags = createGlossaryTags(parseTags(item.definitionTags).filter(tag => !NUMERIC_TAG.test(tag)));
            if (tags) {
                wrapper.appendChild(tags);
            }
            const content = el('div', { className: 'glossary-content' });
            renderContent(content, item.content);
            wrapper.appendChild(content);
            dictWrapper.appendChild(wrapper);
        });
    }
    
    details.appendChild(dictWrapper);
    return details;
}

// ---------------------------------------------------------------------------
// In-popup redirect navigation + back/forward history.
//
// Mirrors the Android popup (assets/hoshi-popup/popup.js): tapping an internal
// redirect/related/inflected link (href "?query=...") asks native to resolve the
// term via LookupEngine (the lookupRedirect handler in PopupWebView.swift, which
// returns the entry count and stashes the entries so getEntry serves them), then
// replaces the popup content in place. History is a pair of DOM-snapshot stacks:
// each snapshot captures the rendered nodes + scroll + the lookupEntries/entryCount
// so that mining/audio keep working after restoring a previous view.
// ---------------------------------------------------------------------------
const backStack = [];
const forwardStack = [];

function snapshot() {
    const container = document.getElementById('entries-container');
    return {
        nodes: [...container.childNodes],
        scrollTop: document.scrollingElement.scrollTop,
        lookupEntries: window.lookupEntries,
        entryCount: window.entryCount,
    };
}

function restore(snap) {
    // Entries of the page being left may still be rendering; they must not be added to this one.
    ++renderGeneration;
    const container = document.getElementById('entries-container');
    container.replaceChildren(...snap.nodes);
    window.lookupEntries = snap.lookupEntries;
    window.entryCount = snap.entryCount;
    audioUrls = {};
    selectedDictionaries = {};
    updateNavControls();
    requestAnimationFrame(() => {
        document.scrollingElement.scrollTop = snap.scrollTop;
    });
}

function navigate(origin, destination) {
    if (!origin.length) {
        return;
    }
    closeOverlay();
    destination.push(snapshot());
    restore(origin.pop());
}

window.navigateBack = () => navigate(backStack, forwardStack);
window.navigateForward = () => navigate(forwardStack, backStack);

function redirect(count) {
    closeOverlay();
    backStack.push(snapshot());
    forwardStack.length = 0;
    window.lookupEntries = undefined;
    window.entryCount = count;
    audioUrls = {};
    selectedDictionaries = {};
    document.getElementById('entries-container').innerHTML = '';
    window.renderPopup();
    requestAnimationFrame(() => {
        document.scrollingElement.scrollTop = 0;
        requestAnimationFrame(() => {
            document.scrollingElement.scrollTop = 0;
        });
    });
}

window.renderPopup = function() {
    const container = document.getElementById('entries-container');
    if (!window.entryCount) {
        return;
    }
    const generation = ++renderGeneration;

    // Back and forward replace `window.lookupEntries`; this render keeps filling its own list.
    const entries = (window.lookupEntries ??= []);
    const entryCount = window.entryCount;

    (async () => {
        for (let idx = 0; idx < entryCount; idx++) {
            const entry = entries[idx] ?? await webkit.messageHandlers.getEntry.postMessage(idx);
            if (generation !== renderGeneration) return;
            if (!entry) continue;

            entries[idx] = entry;

            if (idx > 0) {
                container.appendChild(document.createElement('hr'));
            }

            const entryDiv = el('div', { className: 'entry' });
            entryDiv.appendChild(createEntryHeader(entry, idx));

            if (window.audioEnableAutoplay && window.audioSources?.length && idx === 0) {
                setTimeout(() => {
                    const audioButton = entryDiv.querySelector('.audio-button');
                    if (audioButton) {
                        audioButton.click();
                    }
                }, 70);
            }

            const tags = createTags(entry);
            if (tags) {
                entryDiv.appendChild(tags);
            }

            const grouped = Object.create(null);
            entry.glossaries.forEach(g => {
                (grouped[g.dictionary] ??= []).push({
                    content: g.content,
                    definitionTags: g.definitionTags,
                    termTags: g.termTags
                });
            });

            const dictNames = Object.keys(grouped);
            const [first, ...remaining] = dictNames;
            if (first !== undefined) {
                entryDiv.appendChild(createGlossarySection(first, grouped[first], true, idx));
            }
            container.appendChild(entryDiv);
            for (const dictionary of remaining) {
                await new Promise(r => requestAnimationFrame(r));
                if (generation !== renderGeneration) return;
                entryDiv.appendChild(createGlossarySection(dictionary, grouped[dictionary], false, idx));
            }
            await new Promise(r => requestAnimationFrame(r));
            if (generation !== renderGeneration) return;
        }
        if (generation !== renderGeneration) return;

        container.querySelectorAll('.glossary-content ruby').forEach(ruby => {
            ruby.childNodes.forEach(node => {
                if (node.nodeType === Node.TEXT_NODE && node.textContent.trim()) {
                    const span = document.createElement('span');
                    span.textContent = node.textContent;
                    node.replaceWith(span);
                }
            });
        });
    })();

    updateNavControls();

    // The popup is rendered again when it is restored, so each style is added once.
    if (window.compactGlossaries && !document.getElementById('popup-compact-glossaries')) {
        const glossaryStyle = document.createElement('style');
        glossaryStyle.id = 'popup-compact-glossaries';
        glossaryStyle.textContent = `
            ul[data-sc-content="glossary"],
            ol[data-sc-content="glossary"],
            .glossary-list {
                list-style: none;
                padding-left: 0;
                margin: 0;
            }
            ul[data-sc-content="glossary"] > li,
            ol[data-sc-content="glossary"] > li,
            .glossary-list > li {
                display: inline;
            }
            ul[data-sc-content="glossary"] > li:not(:last-child)::after,
            ol[data-sc-content="glossary"] > li:not(:last-child)::after,
            .glossary-list > li:not(:last-child)::after {
                content: " | ";
                opacity: 0.6;
            }
        `;
        document.body.appendChild(glossaryStyle);
    }

    if (window.compactPitchAccents && !document.getElementById('popup-compact-pitch')) {
        const pitchStyle = document.createElement('style');
        pitchStyle.id = 'popup-compact-pitch';
        pitchStyle.textContent = `
            .pitch-entries, .pitch-entries > li { display: inline; }
            .pitch-entries > li { white-space: nowrap; }
            .pitch-entries > li:not(:last-child)::after { content: " | "; opacity: 0.6; white-space: normal; }
            .pitch-dict-label { margin-right: 4px; }
        `;
        document.body.appendChild(pitchStyle);
    }

    if (window.customCSS && !document.getElementById('popup-custom-css')) {
        const customStyle = document.createElement('style');
        customStyle.id = 'popup-custom-css';
        customStyle.textContent = window.customCSS;
        document.body.appendChild(customStyle);
    }

    if (container.clickAttached) {
        return;
    }
    container.clickAttached = true;
    container.addEventListener('click', (e) => {
        const target = e.target?.nodeType === Node.TEXT_NODE ? e.target.parentElement : e.target;
        if (target?.closest('summary')) {
            return;
        }
        if (!target?.closest('.glossary-content') && !target?.closest('.expr-tag')) {
            webkit.messageHandlers.tapOutside.postMessage(null);
            return;
        }
        const selected = window.hoshiSelection?.selectText(e.clientX, e.clientY, 16);
        if (!selected) {
            webkit.messageHandlers.tapOutside.postMessage(null);
            return;
        }
    });
};
